class MercuryItem::Importer
  # Mercury's largest and default page of transactions.
  TRANSACTIONS_PAGE_SIZE = 1000
  # Stops a paging loop whose pages never come back short.
  MAX_TRANSACTION_PAGES = 100

  attr_reader :mercury_item, :mercury_provider, :sync_start_date

  # sync_start_date: an explicit window start (the sync's), which overrides
  # where each account's fetch would otherwise start.
  def initialize(mercury_item, mercury_provider:, sync_start_date: nil)
    @mercury_item = mercury_item
    @mercury_provider = mercury_provider
    @sync_start_date = sync_start_date
    # The token and endpoint mercury_provider was built with, so a rejection can
    # be matched to the credential it was for.
    @token = mercury_item.token
    @base_url = mercury_item.effective_base_url
  end

  def import
    Rails.logger.info "MercuryItem::Importer - Starting import for item #{mercury_item.id}"
    @import_started_at = Time.current

    # Step 1: Fetch all accounts from Mercury
    mercury_item.balance_readings.clear
    accounts_read_on = Date.current
    accounts_data = fetch_accounts_data
    unless accounts_data
      Rails.logger.error "MercuryItem::Importer - Failed to fetch accounts data for item #{mercury_item.id}"
      return { success: false, error: "Failed to fetch accounts data", accounts_imported: 0, transactions_imported: 0 }
    end

    # Store raw payload
    begin
      mercury_item.upsert_mercury_snapshot!(accounts_data)
    rescue => e
      Rails.logger.error "MercuryItem::Importer - Failed to store accounts snapshot: #{e.message}"
      # Continue with import even if snapshot storage fails
    end

    # Step 2: Update linked accounts and create records for new accounts from API
    accounts_updated = 0
    accounts_created = 0
    accounts_failed = 0
    # By account ID, the balance this import read. Setup can change the stored one later.
    imported_balances = {}

    if accounts_data[:accounts].present?
      # Get linked mercury account IDs (ones actually imported/used by the user)
      linked_account_ids = mercury_item.mercury_accounts
                                       .joins(:account_provider)
                                       .pluck(:account_id)
                                       .map(&:to_s)

      # Get all existing mercury account IDs (linked or not)
      all_existing_ids = mercury_item.mercury_accounts.pluck(:account_id).map(&:to_s)

      accounts_data[:accounts].each do |account_data|
        account_id = account_data[:id]&.to_s
        next unless account_id.present?

        # Mercury uses 'name' or 'nickname' for account name
        account_name = account_data[:nickname].presence || account_data[:name].presence || account_data[:legalBusinessName].presence
        next if account_name.blank?

        if linked_account_ids.include?(account_id)
          # Update existing linked accounts
          begin
            imported_balances[account_id] = import_account(account_data)&.current_balance
            accounts_updated += 1
          rescue => e
            accounts_failed += 1
            Rails.logger.error "MercuryItem::Importer - Failed to update account #{account_id}: #{e.message}"
          end
        elsif !all_existing_ids.include?(account_id)
          # Create new unlinked mercury_account records for accounts we haven't seen before
          # This allows users to link them later via "Setup new accounts"
          begin
            mercury_account = mercury_item.mercury_accounts.build(
              account_id: account_id,
              name: account_name,
              currency: "USD"  # Mercury is US-only, always USD
            )
            mercury_account.upsert_mercury_snapshot!(account_data)
            accounts_created += 1
            Rails.logger.info "MercuryItem::Importer - Created new unlinked account record for #{account_id}"
          rescue => e
            accounts_failed += 1
            Rails.logger.error "MercuryItem::Importer - Failed to create account #{account_id}: #{e.message}"
          end
        end
      end
    end

    accounts_failed += unrefreshed_linked_credit_accounts_count(imported_balances.keys)

    Rails.logger.info "MercuryItem::Importer - Updated #{accounts_updated} accounts, created #{accounts_created} new (#{accounts_failed} failed)"

    # Step 3: Fetch transactions only for linked accounts with active status
    transactions_imported = 0
    transactions_failed = 0

    mercury_item.mercury_accounts.joins(:account).merge(Account.visible).each do |mercury_account|
      begin
        result = fetch_and_store_transactions(mercury_account)
        if result[:success]
          transactions_imported += result[:transactions_count]
        else
          transactions_failed += 1
        end
      rescue => e
        transactions_failed += 1
        Rails.logger.error "MercuryItem::Importer - Failed to fetch/store transactions for account #{mercury_account.account_id}: #{e.message}"
        # Continue with other accounts even if one fails
      end

      if imported_balances.key?(mercury_account.account_id)
        mercury_item.balance_read(mercury_account, on: accounts_read_on, balance: imported_balances[mercury_account.account_id], payments_fetched: result.present? && result[:success] && !result[:leaves_gap])
      end
    end

    # Listing accounts doesn't prove the token can read transactions, so an earlier
    # auth failure is cleared only once every transaction fetch has worked. The
    # locked row decides whether there is a warning to clear: one recorded by an
    # overlapping import after this item was loaded isn't on mercury_item.
    clear_requires_update if transactions_failed.zero?

    Rails.logger.info "MercuryItem::Importer - Completed import for item #{mercury_item.id}: #{accounts_updated} accounts updated, #{accounts_created} new accounts discovered, #{transactions_imported} transactions"

    {
      success: accounts_failed == 0 && transactions_failed == 0,
      accounts_updated: accounts_updated,
      accounts_created: accounts_created,
      accounts_failed: accounts_failed,
      transactions_imported: transactions_imported,
      transactions_failed: transactions_failed
    }
  end

  private

    def fetch_accounts_data
      begin
        accounts_data = mercury_provider.get_accounts
      rescue Provider::Mercury::MercuryError => e
        # Handle authentication errors by marking item as requiring update
        if e.error_type == :unauthorized || e.error_type == :access_forbidden
          mark_requires_update
          # Fail the sync instead of completing it with nothing imported
          raise
        end
        Rails.logger.error "MercuryItem::Importer - Mercury API error: #{e.message}"
        return nil
      rescue JSON::ParserError => e
        Rails.logger.error "MercuryItem::Importer - Failed to parse Mercury API response: #{e.message}"
        return nil
      rescue => e
        Rails.logger.error "MercuryItem::Importer - Unexpected error fetching accounts: #{e.class} - #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
        return nil
      end

      # Validate response structure
      unless accounts_data.is_a?(Hash)
        Rails.logger.error "MercuryItem::Importer - Invalid accounts_data format: expected Hash, got #{accounts_data.class}"
        return nil
      end

      # Handle errors if present in response
      if accounts_data[:error].present?
        handle_error(accounts_data[:error])
        return nil
      end

      capture_credit_fetch_diagnostic

      accounts_data
    end

    def unrefreshed_linked_credit_accounts_count(updated_account_ids)
      credit_error = transient_credit_error
      return 0 unless credit_error

      affected_count = mercury_item.mercury_accounts
                                   .joins(:account)
                                   .merge(Account.visible)
                                   .includes(:linked_account)
                                   .count { |ma| credit_account?(ma) && !updated_account_ids.include?(ma.account_id.to_s) }

      if affected_count.positive?
        Rails.logger.error "MercuryItem::Importer - Failed to refresh balance for #{affected_count} linked credit account(s) because GET /credit failed (#{credit_error[:error_type]})"
      end

      affected_count
    end

    def transient_credit_error
      return nil unless mercury_provider.respond_to?(:last_credit_error)

      credit_error = mercury_provider.last_credit_error
      return nil if credit_error.blank? || credit_error[:error_type].in?(%i[access_forbidden not_found])

      credit_error
    end

    def credit_account?(mercury_account)
      return true if mercury_account.linked_account&.accountable_type == "CreditCard"

      meta = mercury_account.institution_metadata || {}
      return true if meta["account_type"].to_s.casecmp?("credit") || meta["account_kind"].to_s.casecmp?("credit")

      raw = mercury_account.raw_payload.to_h.with_indifferent_access
      raw[:kind].to_s.casecmp?("credit") || raw[:type].to_s.casecmp?("credit")
    end

    def capture_credit_fetch_diagnostic
      return unless mercury_provider.respond_to?(:last_credit_error)

      credit_error = mercury_provider.last_credit_error
      return if credit_error.blank?

      if credit_error[:error_type].in?(%i[access_forbidden not_found])
        Rails.logger.debug do
          "MercuryItem::Importer - Skipped Mercury GET /credit (#{credit_error[:error_type]}): #{credit_error[:message]}"
        end
        return
      end

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Skipped Mercury GET /credit (#{credit_error[:error_type]}): #{credit_error[:message]}",
        source: self.class.name,
        provider_key: "mercury",
        family: mercury_item.family,
        metadata: {
          endpoint: "/credit",
          error_type: credit_error[:error_type].to_s,
          error: credit_error[:message]
        }
      )
    end

    def import_account(account_data)
      # Validate account data structure
      unless account_data.is_a?(Hash)
        Rails.logger.error "MercuryItem::Importer - Invalid account_data format: expected Hash, got #{account_data.class}"
        raise ArgumentError, "Invalid account data format"
      end

      account_id = account_data[:id]

      # Validate required account_id
      if account_id.blank?
        Rails.logger.warn "MercuryItem::Importer - Skipping account with missing ID"
        raise ArgumentError, "Account ID is required"
      end

      # Only find existing accounts, don't create new ones during sync
      mercury_account = mercury_item.mercury_accounts.find_by(
        account_id: account_id.to_s
      )

      # Skip if account wasn't previously selected
      unless mercury_account
        Rails.logger.debug "MercuryItem::Importer - Skipping unselected account #{account_id}"
        return
      end

      begin
        mercury_account.upsert_mercury_snapshot!(account_data)
        mercury_account.save!
      rescue ActiveRecord::RecordInvalid => e
        Rails.logger.error "MercuryItem::Importer - Failed to save mercury_account: #{e.message}"
        raise StandardError.new("Failed to save account: #{e.message}")
      end

      mercury_account
    end

    def fetch_and_store_transactions(mercury_account)
      start_date = transaction_window_start(mercury_account)
      fetched_on = Date.current
      Rails.logger.info "MercuryItem::Importer - Fetching transactions for account #{mercury_account.account_id} from #{start_date}"

      begin
        transactions_data = fetch_transaction_pages(mercury_account, start_date: start_date)

        # Validate response structure
        unless transactions_data.is_a?(Hash)
          Rails.logger.error "MercuryItem::Importer - Invalid transactions_data format for account #{mercury_account.account_id}"
          return { success: false, transactions_count: 0, error: "Invalid response format" }
        end

        transactions_count = transactions_data[:transactions]&.count || 0
        Rails.logger.info "MercuryItem::Importer - Fetched #{transactions_count} transactions for account #{mercury_account.account_id}"

        # A window that starts after the earliest day still to fetch leaves the
        # days between them unfetched, so that day stays the next start.
        leaves_gap = mercury_account.with_lock do
          store_transactions(mercury_account, transactions_data[:transactions]) if transactions_count.positive?
          resume_from = mercury_account.transactions_sync_start_date
          if start_date <= resume_from
            mercury_account.update!(transactions_sync_start_date: [ resume_from, fetched_on - 7.days ].max)
          end
          start_date > resume_from
        end

        { success: true, transactions_count: transactions_count, leaves_gap: leaves_gap }
      rescue Provider::Mercury::MercuryError => e
        # A token that can list accounts but not read their transactions still needs updating.
        mark_requires_update if e.error_type == :unauthorized || e.error_type == :access_forbidden
        Rails.logger.error "MercuryItem::Importer - Mercury API error for account #{mercury_account.id}: #{e.message}"
        { success: false, transactions_count: 0, error: e.message }
      rescue JSON::ParserError => e
        Rails.logger.error "MercuryItem::Importer - Failed to parse transaction response for account #{mercury_account.id}: #{e.message}"
        { success: false, transactions_count: 0, error: "Failed to parse response" }
      rescue => e
        Rails.logger.error "MercuryItem::Importer - Unexpected error fetching transactions for account #{mercury_account.id}: #{e.class} - #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
        { success: false, transactions_count: 0, error: "Unexpected error: #{e.message}" }
      end
    end

    def store_transactions(mercury_account, transactions)
      existing_transactions = mercury_account.raw_transactions_payload.to_a

      # Build a map of existing transaction IDs for efficient lookup
      existing_by_id = existing_transactions.index_by { |tx| tx.with_indifferent_access[:id] }

      new_transactions = []
      updated_transactions = []

      transactions.each do |tx|
        next unless tx.is_a?(Hash)

        tx_data = tx.with_indifferent_access
        tx_id   = tx_data[:id]
        next unless tx_id.present?

        if existing_by_id.key?(tx_id)
          existing = existing_by_id[tx_id].with_indifferent_access
          # Mercury reuses the same transaction ID when a pending entry posts.
          # Replace the stored copy so the processor clears the pending flag.
          if existing[:status] == "pending" && tx_data[:status] != "pending"
            existing_by_id[tx_id] = tx
            updated_transactions << tx_id
          end
        else
          new_transactions << tx
        end
      end

      if new_transactions.any? || updated_transactions.any?
        merged = existing_by_id.values + new_transactions
        DebugLogEntry.capture(
          category: "provider_sync",
          level: "info",
          message: "Storing #{new_transactions.count} new, #{updated_transactions.count} status-updated transactions for account #{mercury_account.account_id}",
          source: self.class.name,
          provider_key: "mercury",
          family: mercury_item.family,
          metadata: { account_id: mercury_account.account_id, new_count: new_transactions.count, updated_count: updated_transactions.count }
        )
        mercury_account.upsert_mercury_transactions_snapshot!(merged)
      else
        DebugLogEntry.capture(
          category: "provider_sync",
          level: "info",
          message: "No new or updated transactions for account #{mercury_account.account_id}",
          source: self.class.name,
          provider_key: "mercury",
          family: mercury_item.family,
          metadata: { account_id: mercury_account.account_id }
        )
      end
    end

    # Every page from start_date, each transaction id once. A short page is the
    # last: Mercury does not document what the response's total counts. A full
    # page with no new ids ends it too, with a warning, for an API that ignores
    # the offset.
    def fetch_transaction_pages(mercury_account, start_date:)
      transactions = []
      seen_ids = Set.new

      MAX_TRANSACTION_PAGES.times do |page|
        offset = page * transactions_page_size
        data = mercury_provider.get_account_transactions(
          mercury_account.account_id,
          start_date: start_date,
          offset: offset,
          limit: transactions_page_size
        )
        unless data.is_a?(Hash) && data[:transactions].is_a?(Array)
          DebugLogEntry.capture(
            category: "provider_sync_error",
            level: "error",
            message: "Mercury transaction page did not contain a transactions array",
            source: self.class.name,
            provider_key: "mercury",
            family: mercury_item.family,
            account_provider: mercury_account.account_provider,
            metadata: { mercury_item_id: mercury_item.id, account_id: mercury_account.account_id, offset: offset }
          )
          return nil
        end

        batch = data[:transactions]
        transactions.concat(batch)
        return { transactions: unique_transactions(transactions) } if batch.size < transactions_page_size

        new_ids = batch.filter_map { |tx| tx.with_indifferent_access[:id] if tx.is_a?(Hash) }.to_set - seen_ids
        if new_ids.empty?
          Rails.logger.warn "MercuryItem::Importer - Stopped paging transactions for account #{mercury_account.account_id}: a full page repeated earlier ids"
          DebugLogEntry.capture(
            category: "provider_sync_warning",
            level: "warn",
            message: "Stopped paging transactions: a full page repeated earlier ids; later transactions may not be fetched",
            source: self.class.name,
            provider_key: "mercury",
            family: mercury_item.family,
            account_provider: mercury_account.account_provider,
            metadata: { mercury_item_id: mercury_item.id, account_id: mercury_account.account_id, offset: offset, page_size: transactions_page_size }
          )
          raise Provider::Mercury::MercuryError.new("Mercury repeated a full transaction page", :incomplete_pagination)
        end

        seen_ids.merge(new_ids)
      end

      Rails.logger.warn "MercuryItem::Importer - Stopped paging transactions for account #{mercury_account.account_id} after #{MAX_TRANSACTION_PAGES} pages"
      DebugLogEntry.capture(
        category: "provider_sync_warning",
        level: "warn",
        message: "Stopped paging transactions at the page cap; later transactions were not fetched",
        source: self.class.name,
        provider_key: "mercury",
        family: mercury_item.family,
        account_provider: mercury_account.account_provider,
        metadata: { mercury_item_id: mercury_item.id, account_id: mercury_account.account_id, pages: MAX_TRANSACTION_PAGES, page_size: transactions_page_size }
      )
      raise Provider::Mercury::MercuryError.new("Mercury transaction page limit reached", :incomplete_pagination)
    end

    def unique_transactions(transactions)
      transactions.uniq { |tx| tx.is_a?(Hash) ? tx.with_indifferent_access[:id] : tx }
    end

    def transactions_page_size
      TRANSACTIONS_PAGE_SIZE
    end

    # Pin the earliest unverified date before the request. Failed fetches and
    # successful explicit windows starting later must leave it available to retry.
    def transaction_window_start(account)
      account.with_lock do
        resume_from = account.transactions_sync_start_date || initial_sync_start_date(account)
        start_date = sync_start_date&.to_date || resume_from
        earliest = [ resume_from, start_date ].min
        account.update!(transactions_sync_start_date: earliest) unless account.transactions_sync_start_date == earliest
        start_date
      end
    end

    def initial_sync_start_date(account)
      if account.raw_transactions_payload.present?
        last_sync = mercury_item.last_synced_at
        return last_sync ? last_sync.to_date - 7.days : 90.days.ago.to_date
      end

      [ account.created_at.to_date - 7.days, 90.days.ago.to_date ].max
    end

    # Each rejection is stamped, even a repeated one, so an overlapping import
    # that started earlier can tell it apart from the warning it saw at startup.
    # A rejection of a token or endpoint the user has since replaced says nothing
    # about the current one, so it isn't recorded.
    def mark_requires_update
      update_status_under_lock(:requires_update) do |item|
        next unless fetched_with_current_credentials?(item)

        item.update!(status_attributes(item, status: :requires_update, requires_update_at: Time.current))
      end
    end

    # Only a warning recorded before this import started is proven stale by it;
    # one recorded since came from a newer request and stays visible. A success
    # with a token or endpoint the user has since replaced says nothing about the
    # current one either, so the warning stays until an import with it succeeds.
    def clear_requires_update
      update_status_under_lock(:good) do |item|
        next unless item.requires_update?
        next unless fetched_with_current_credentials?(item)
        # Without the column we can't rule out a newer rejection.
        next unless stamped?(item)
        next if item.requires_update_at && item.requires_update_at >= @import_started_at.floor(6)

        item.update!(status_attributes(item, status: :good, requires_update_at: nil))
      end
    end

    def fetched_with_current_credentials?(item)
      item.token == @token && item.effective_base_url == @base_url
    end

    # Until the migration that adds requires_update_at has run, the status is
    # written without the stamp, so a rejection is still recorded during a deploy.
    def stamped?(item)
      item.has_attribute?(:requires_update_at)
    end

    def status_attributes(item, status:, requires_update_at:)
      stamped?(item) ? { status: status, requires_update_at: requires_update_at } : { status: status }
    end

    # Writes the status through a freshly locked row, because a failed snapshot
    # write can leave mercury_item with unsaved changes, then copies the result
    # back. A failed write is captured for support, so it doesn't abort the import.
    def update_status_under_lock(status)
      # A worker that loaded MercuryItem's columns before the migration adding
      # requires_update_at ran keeps that list, so it is read again until the
      # column appears.
      MercuryItem.reset_column_information unless MercuryItem.column_names.include?("requires_update_at")

      item = MercuryItem.transaction do
        MercuryItem.lock.find(mercury_item.id).tap { |locked_item| yield locked_item }
      end

      mercury_item.status = item.status
      mercury_item.clear_attribute_changes([ :status ])
      copy_requires_update_at(item)
    rescue => e
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "error",
        message: "Failed to set Mercury item #{mercury_item.id} status to #{status}: #{e.message}",
        source: self.class.name,
        provider_key: "mercury",
        family: mercury_item.family,
        metadata: {
          mercury_item_id: mercury_item.id,
          status: status.to_s,
          error_class: e.class.name,
          error: e.message
        }
      )
    end

    # mercury_item may have been loaded without the column, before the migration ran.
    def copy_requires_update_at(item)
      return unless stamped?(item)

      mercury_item.requires_update_at = item.requires_update_at
      mercury_item.clear_attribute_changes([ :requires_update_at ])
    rescue ActiveModel::MissingAttributeError
      nil
    end

    def handle_error(error_message)
      # Mark item as requiring update for authentication-related errors
      error_msg_lower = error_message.to_s.downcase
      needs_update = error_msg_lower.include?("authentication") ||
                     error_msg_lower.include?("unauthorized") ||
                     error_msg_lower.include?("api key") ||
                     error_msg_lower.include?("api token")

      if needs_update
        mark_requires_update
      end

      Rails.logger.error "MercuryItem::Importer - API error: #{error_message}"
      raise Provider::Mercury::MercuryError.new(
        "Mercury API error: #{error_message}",
        :api_error
      )
    end
end
