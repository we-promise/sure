# frozen_string_literal: true

class GocardlessItem::Importer
  include SyncStats::Collector
  include GocardlessAccount::DataHelpers

  attr_reader :gocardless_item, :gocardless_provider, :sync

  def initialize(gocardless_item, gocardless_provider:, sync: nil)
    @gocardless_item = gocardless_item
    @gocardless_provider = gocardless_provider
    @sync = sync
  end

  class CredentialsError < StandardError; end

  def import
    Rails.logger.info "GocardlessItem::Importer - Starting import for item #{gocardless_item.id}"

    credentials = gocardless_item.gocardless_credentials
    unless credentials
      raise CredentialsError, "No Gocardless credentials configured for item #{gocardless_item.id}"
    end

    # Step 1: Fetch and store all accounts
    import_accounts(credentials)

    # Step 2: transactions for linked accounts, plus every account never fetched yet.
    # UK banks only release more than 90 days of history just after the customer has
    # authenticated, so the sync started by the consent callback fetches the full
    # window before setup links anything; the rows wait in the snapshot until then.
    accounts_to_fetch.each do |gocardless_account|
      next if @rate_limited_account_ids&.include?(gocardless_account.account_id)

      import_transactions(gocardless_account, credentials)
    end

    persist_stats!

    # Update raw payload on the item
    gocardless_item.upsert_gocardless_snapshot!(stats)

    # Report partial failures after every account has been tried; the syncer
    # processes successful snapshots before failing, so the cursor does not advance.
    {
      success: @transaction_failure.nil? && stats.fetch("accounts_skipped", 0).zero?,
      transactions_failed: stats.fetch("transactions_failed", 0),
      accounts_failed: stats.fetch("accounts_skipped", 0),
      stats: stats.except("errors")
    }
  rescue Provider::Gocardless::AuthenticationError => e
    gocardless_item.update!(status: :requires_update)
    gocardless_item.capture_debug("GoCardless authentication failed", error: e, source: self.class.name) unless e.error_type == :consent_expired
    raise
  end

  private

    def stats
      @stats ||= {}
    end

    def persist_stats!
      return unless sync&.respond_to?(:sync_stats)
      merged = (sync.sync_stats || {}).merge(stats)
      sync.update_columns(sync_stats: merged)
    end

    def import_accounts(credentials)
      Rails.logger.info "GocardlessItem::Importer - Fetching accounts"

      # A requisition holds the user's consent and only lists account ids once the user
      # has finished authorising at the bank (status LN). Anything else means the
      # connection is not usable yet, and is not an error worth failing the sync over.
      requisition = gocardless_provider.get_requisition(
        requisition_id: gocardless_item.requisition_id
      )
      stats["api_requests"] = stats.fetch("api_requests", 0) + 1

      gocardless_item.update(requisition_status: requisition[:status])

      if requisition[:status].to_s == "EX"
        gocardless_item.update!(status: :requires_update)
        error = Provider::Gocardless::AuthenticationError.new("GoCardless consent has expired; reconnect the bank", :consent_expired)
        gocardless_item.capture_debug("GoCardless consent expired", error: error, level: "warn", source: self.class.name)
        raise error
      end

      account_ids = Array(requisition[:accounts]).map(&:to_s).reject(&:blank?)

      if account_ids.empty?
        Rails.logger.info "GocardlessItem::Importer - Requisition #{requisition[:status]} with no accounts yet"
        stats["total_accounts"] = 0
        persist_stats!
        return
      end

      stats["total_accounts"] = account_ids.size
      @requisition_account_ids = account_ids
      upstream_account_ids = []
      fetch_failed = false

      account_ids.each do |account_id|
        begin
          import_account(account_id, credentials)
          upstream_account_ids << account_id
        rescue Provider::Gocardless::GocardlessError => e
          # A rate-limited account is a normal daily condition, not a broken one. Keep it
          # in upstream_account_ids so the pruner does not delete an account that is
          # merely quota-blocked today.
          if e.rate_limited?
            Rails.logger.info "GocardlessItem::Importer - Account #{account_id} rate limited, skipping until quota resets"
            record_rate_limit(account_id, e)
            upstream_account_ids << account_id
            fetch_failed = true
          else
            record_account_failure(account_id, e)
            fetch_failed = true
          end
        rescue => e
          fetch_failed = true
          record_account_failure(account_id, e)
        end
      end

      persist_stats!

      # A partial fetch is not proof the other accounts are gone.
      prune_removed_accounts(account_ids) unless fetch_failed
    end

    # GoCardless splits one account across three endpoints, and each call is charged
    # against a small per-account daily quota, so they are fetched once here and stitched
    # into a single payload rather than re-fetched per consumer.
    def import_account(account_id, credentials)
      return if account_id.blank?

      gocardless_account = gocardless_item.gocardless_accounts.find_or_initialize_by(account_id: account_id)

      metadata = gocardless_provider.get_account(account_id: account_id)
      stats["api_requests"] = stats.fetch("api_requests", 0) + 1

      # Details (name, currency, product) rarely change and spend the same small daily
      # quota as balances and transactions, so they are fetched once per account.
      details = nil
      if gocardless_account.new_record? || gocardless_account.stored_details.blank?
        details = gocardless_provider.get_account_details(account_id: account_id)[:account] || {}
        stats["api_requests"] += 1
      end

      balances = gocardless_provider.get_account_balances(account_id: account_id)
      stats["api_requests"] += 1

      account_data = {
        id: account_id,
        institution_id: metadata[:institution_id],
        iban: metadata[:iban],
        status: metadata[:status],
        owner_name: metadata[:owner_name],
        details: details,
        balances: Array(balances[:balances])
      }

      if gocardless_account.new_record? && (reissued = reissued_account_for(account_data))
        reissued.account_id = account_id
        gocardless_account = reissued
      end

      gocardless_account.upsert_from_gocardless!(account_data)

      stats["accounts_imported"] = stats.fetch("accounts_imported", 0) + 1
    end

    def accounts_to_fetch
      gocardless_item.gocardless_accounts.reload.select do |gocardless_account|
        gocardless_account.account_provider.present? || gocardless_account.raw_transactions_payload.nil?
      end
    end

    def import_transactions(gocardless_account, credentials)
      Rails.logger.info "GocardlessItem::Importer - Fetching transactions for account #{gocardless_account.id}"

      begin
        # Determine date range
        start_date = calculate_transaction_start_date(gocardless_account)
        end_date = Date.current

        response = gocardless_provider.get_account_transactions(
          account_id: gocardless_account.gocardless_account_id,
          date_from: start_date,
          date_to: end_date
        )

        # GoCardless returns booked and pending separately. Both are kept, tagged so the
        # processor can mark pending entries, because a pending transaction becomes a
        # booked one later and must reconcile rather than duplicate.
        booked = Array(response.dig(:transactions, :booked)).map { |t| t.merge(pending: false) }
        pending = Array(response.dig(:transactions, :pending)).map { |t| t.merge(pending: true) }
        transactions_data = booked + pending

        stats["api_requests"] = stats.fetch("api_requests", 0) + 1

        # Reconcile even an empty response: a covered pending hold that is no longer
        # returned has been cancelled and must leave the snapshot.
        # An empty first fetch is still stored, so the account is not fetched again
        # every sync while it sits unlinked.
        first_fetch = gocardless_account.raw_transactions_payload.nil?
        existing = gocardless_account.raw_transactions_payload || []
        merged = merge_transactions(existing, transactions_data, covered_from: start_date)
        gocardless_account.upsert_gocardless_transactions_snapshot!(merged) if first_fetch || merged != existing
        stats["transactions_found"] = stats.fetch("transactions_found", 0) + transactions_data.size if transactions_data.any?
      rescue Provider::Gocardless::GocardlessError => e
        if e.rate_limited?
          # Daily quota is a normal condition; the next sync's window overlaps this one.
          Rails.logger.info "GocardlessItem::Importer - Transactions for account #{gocardless_account.id} rate limited"
          record_rate_limit(gocardless_account.account_id, e, gocardless_account: gocardless_account)
        else
          record_transaction_failure(gocardless_account, e)
        end
      rescue => e
        record_transaction_failure(gocardless_account, e)
      end
    end

    # Swallowing a failed fetch would let the sync succeed and advance last_synced_at, so
    # anything that outlasts the incremental overlap window is never requested again.
    def record_transaction_failure(gocardless_account, error)
      stats["transactions_failed"] = stats.fetch("transactions_failed", 0) + 1
      Rails.logger.warn "GocardlessItem::Importer - Failed to fetch transactions: #{error.message}"
      register_error(error, context: "transactions", account_id: gocardless_account.id)

      gocardless_item.capture_debug("GoCardless transaction fetch failed", error: error, gocardless_account: gocardless_account, source: self.class.name)

      @transaction_failure ||= error
    end

    def record_account_failure(account_id, error)
      Rails.logger.error "GocardlessItem::Importer - Failed to import account #{account_id}: #{error.message}"
      stats["accounts_skipped"] = stats.fetch("accounts_skipped", 0) + 1
      register_error(error, account_data: { account_id: account_id })
      gocardless_item.capture_debug("GoCardless account fetch failed", error: error, source: self.class.name, provider_account_id: account_id)
    end

    # A spent quota is normal, but every further call for that account today is also
    # refused and only burns the reset window, so its remaining calls are skipped.
    def record_rate_limit(account_id, error, gocardless_account: nil)
      (@rate_limited_account_ids ||= Set.new) << account_id
      stats["accounts_rate_limited"] = stats.fetch("accounts_rate_limited", 0) + 1
      stats["rate_limit_reset_seconds"] = [ stats["rate_limit_reset_seconds"], error.retry_after ].compact.max
      register_error(error, context: "rate_limited", account_id: account_id, retry_after: error.retry_after)
      gocardless_item.capture_debug("GoCardless daily quota reached", error: error, gocardless_account: gocardless_account,
                                    level: "info", source: self.class.name, provider_account_id: account_id, retry_after: error.retry_after)
    end

    def calculate_transaction_start_date(gocardless_account)
      user_start = gocardless_account.sync_start_date
      return user_start if user_start.present?

      # First fetch: everything the agreement granted.
      if gocardless_account.raw_transactions_payload.nil?
        days = gocardless_item.max_historical_days.presence || Provider::Gocardless::DEFAULT_MAX_HISTORICAL_DAYS
        return days.to_i.days.ago.to_date
      end

      # Afterwards: overlap the last sync by a week to catch late postings. Banks refuse
      # more than 90 days once the authentication is old, so never ask for more.
      floor = Provider::Gocardless::DEFAULT_MAX_HISTORICAL_DAYS.days.ago.to_date
      return floor if gocardless_item.last_synced_at.blank?

      [ (gocardless_item.last_synced_at - 7.days).to_date, floor ].max
    end

    # Merge by identity, preferring newer data. A pending hold inside the fetched window
    # that the bank no longer returns was cancelled (a posted one comes back as booked),
    # so it is dropped; pending rows older than the window are left alone.
    def merge_transactions(existing, new_transactions, covered_from: nil)
      by_id = {}
      existing.each { |t| by_id[transaction_key(t)] = t }
      new_keys = new_transactions.map { |t| transaction_key(t) }
      if covered_from
        by_id.delete_if { |key, t| !new_keys.include?(key) && cancelled_pending?(t, covered_from) }
      end
      new_transactions.each { |t| by_id[transaction_key(t)] = t }
      by_id.values
    end

    def cancelled_pending?(transaction, covered_from)
      data = transaction.with_indifferent_access
      return false unless data[:pending]

      date = parse_date(data[:bookingDate] || data[:valueDate] || data[:bookingDateTime] || data[:valueDateTime])
      date.present? && date >= covered_from
    end

    # Identity of a transaction for snapshot de-duplication, shared with the
    # transactions processor. The generated default looked for names GoCardless does not
    # use, so every transaction got the same key and a statement collapsed into one row.
    def transaction_key(transaction)
      transaction_identity(transaction)
    end

    # A new consent can reissue account ids for the same bank account. Matching on IBAN
    # moves the existing record (and its linked account and history) onto the new id,
    # instead of creating a duplicate and pruning the original. Multi-currency accounts
    # share one IBAN across pockets, so the currency must match too, and an ambiguous
    # match moves nothing. Compared in Ruby: raw_payload is encrypted.
    def reissued_account_for(account_data)
      iban = account_data[:iban].presence || account_data.dig(:details, :iban).presence
      return if iban.blank?

      currency = account_data.dig(:details, :currency).presence ||
                 Array(account_data[:balances]).first&.dig(:balanceAmount, :currency)

      candidates = gocardless_item.gocardless_accounts
        .where.not(account_id: @requisition_account_ids)
        .select { |candidate| candidate.iban.to_s == iban.to_s && candidate.currency.to_s == currency.to_s }

      candidates.one? ? candidates.first : nil
    end

    def prune_removed_accounts(upstream_account_ids)
      return if upstream_account_ids.empty?

      # Find accounts that exist locally but not upstream
      removed = gocardless_item.gocardless_accounts
        .where.not(account_id: upstream_account_ids)

      if removed.any?
        Rails.logger.info "GocardlessItem::Importer - Pruning #{removed.count} removed accounts"
        removed.destroy_all
      end
    end

    def register_error(error, **context)
      stats["errors"] ||= []
      stats["errors"] << {
        message: error.message,
        context: context.to_s,
        timestamp: Time.current.iso8601
      }
    end
end
