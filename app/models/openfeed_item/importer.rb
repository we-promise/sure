# frozen_string_literal: true

class OpenfeedItem::Importer
  include SyncStats::Collector
  include OpenfeedAccount::DataHelpers

  INCREMENTAL_OVERLAP_DAYS = 7 # catches transactions the bank posts late

  # These end the whole import. Any other error costs only the account it happened on.
  FATAL_ERRORS = [ Provider::Openfeed::AuthenticationError, Provider::Openfeed::CreditsExhaustedError ].freeze

  attr_reader :openfeed_item, :openfeed_provider, :sync, :fetched_at

  def initialize(openfeed_item, openfeed_provider:, sync: nil, fetched_at: Time.current)
    @openfeed_item = openfeed_item
    @openfeed_provider = openfeed_provider
    @sync = sync
    @fetched_at = fetched_at
  end

  def import
    openfeed_accounts = import_accounts
    openfeed_accounts.each { |openfeed_account| import_balance(openfeed_account) }

    # Read again, so an account linked while the balances were fetched is included
    linked_accounts = openfeed_item.linked_openfeed_accounts
      .where(id: openfeed_accounts.map(&:id))
      .includes(account_provider: :account)
      .order(:created_at)
      .to_a
    linked_accounts.each { |openfeed_account| import_transactions(openfeed_account) }
    linked_accounts.each { |openfeed_account| import_loan_details(openfeed_account) }

    merge_sync_stats(sync, stats)

    failures = stats.slice("accounts_failed", "transactions_failed", "balances_failed").symbolize_keys
    { success: failures.values.all?(&:zero?), **failures }
  rescue Provider::Openfeed::AuthenticationError
    openfeed_item.mark_sign_in_ended!
    raise
  end

  private

    def stats
      @stats ||= {
        "accounts_failed" => 0,
        "accounts_not_listed" => 0,
        "balances_failed" => 0,
        "transactions_failed" => 0,
        "transactions_unusable" => 0,
        "account_details_failed" => 0
      }
    end

    # Returns the stored accounts openfeed still lists. A linked account it no longer
    # lists is kept, but its data is no longer shared, so nothing is requested for it.
    def import_accounts
      accounts_data = openfeed_provider.list_accounts
      listed_ids = accounts_data.filter_map { |account_data| account_data["accountId"].presence }

      accounts_data.each { |account_data| import_account(account_data) }

      prune_removed_accounts(listed_ids)
      stats["accounts_not_listed"] = openfeed_item.linked_openfeed_accounts.where.not(account_id: listed_ids).count

      openfeed_item.openfeed_accounts
        .where(account_id: listed_ids)
        .includes(account_provider: :account)
        .order(:created_at)
        .to_a
    end

    # Built outside the item's association, where an account that cannot be stored
    # would make every later save of the item fail.
    def import_account(account_data)
      openfeed_account = OpenfeedAccount.find_or_initialize_by(
        openfeed_item_id: openfeed_item.id,
        account_id: account_data["accountId"]
      )
      count_failure("accounts_failed", "Failed to store an openfeed account", openfeed_account, bank: account_data["providerName"]) do
        openfeed_account.upsert_from_openfeed!(account_data)
      end
    end

    # An empty list is not trusted to mean that every account was removed
    def prune_removed_accounts(listed_ids)
      return if listed_ids.empty?

      openfeed_item.openfeed_accounts.without_linked.where.not(account_id: listed_ids).each do |openfeed_account|
        openfeed_account.with_lock { openfeed_account.destroy unless openfeed_account.account_provider }
      rescue => e
        capture_failure("Failed to remove an openfeed account that is no longer listed", e, openfeed_account)
      end
    end

    def import_balance(openfeed_account)
      account = openfeed_account.account_provider&.account
      return unless account ? account.status.in?(Account::VISIBLE_STATUSES) : !openfeed_account.ignored?

      count_failure("balances_failed", "Failed to fetch an openfeed balance", openfeed_account) do
        openfeed_account.upsert_balance!(openfeed_provider.get_balance(openfeed_account.account_id), fetched_at: fetched_at)
      rescue Provider::Openfeed::BalanceUnavailableError
        # The bank has no live balance, so the stored one stays
      end
    end

    def import_transactions(openfeed_account)
      count_failure("transactions_failed", "Failed to import openfeed transactions", openfeed_account) do
        pending, stored = (openfeed_account.raw_transactions_payload || []).partition { |row| pending_row?(row) }
        unless incremental?(openfeed_account)
          # Cleared first: if the fetch fails, processing the old rows would make the next import
          # incremental. nil, because an empty list would settle every pending entry.
          openfeed_account.upsert_openfeed_transactions_snapshot!(nil)
          stored = []
        end

        fetched = openfeed_provider.get_transactions(
          account_id: openfeed_account.account_id,
          oldest_date: oldest_transaction_date(openfeed_account, stored, pending)
        )
        fetched = fetched.reject { |row| pending_row?(row) } unless Setting.syncs_include_pending
        # Only fetched rows count: an undated one can stay stored, and would warn on every sync
        stats["transactions_unusable"] += fetched.count { |row| !usable_row?(row) }
        # Stored pending rows are left out: one may have posted under a new id
        openfeed_account.upsert_openfeed_transactions_snapshot!(merge_transactions(stored, fetched))
      end
    end

    def import_loan_details(openfeed_account)
      return unless openfeed_account.current_account&.accountable_type == "Loan"

      count_failure("account_details_failed", "Failed to fetch openfeed loan details", openfeed_account) do
        detail = openfeed_provider.get_account_detail(openfeed_account.account_id)
        openfeed_account.upsert_account_details!(detail, fetched_at: fetched_at)
      end
    end

    # An account with nothing imported since it was linked needs its whole history,
    # because imported rows do not stay stored.
    def incremental?(openfeed_account)
      openfeed_account.raw_transactions_payload.present? &&
        openfeed_item.last_synced_at.present? &&
        imported_since_linked?(openfeed_account)
    end

    # Counting back from the newest stored row, not only from the last sync, rereads
    # what was missed while this account failed or was not listed. A pending
    # row can be older still, so the request reaches back to the oldest one.
    def oldest_transaction_date(openfeed_account, stored, pending)
      chosen = openfeed_account.sync_start_date
      start = if stored.empty?
        chosen || openfeed_item.default_sync_start_date(fetched_at)
      else
        newest_stored = stored.filter_map { |row| transaction_date(row, time_zone: "UTC") }.max
        [ newest_stored, openfeed_item.last_synced_at.to_date ].compact.min - INCREMENTAL_OVERLAP_DAYS.days
      end

      oldest_pending = pending.filter_map { |row| transaction_date(row, time_zone: "UTC") }.min
      [ [ start, oldest_pending ].compact.min, chosen ].compact.max
    end

    # Entries older than the link may be another openfeed account's
    def imported_since_linked?(openfeed_account)
      linked_at = openfeed_account.account_provider.created_at
      openfeed_account.current_account.entries.exists?(source: "openfeed", created_at: linked_at..)
    end

    # A row without an id cannot be matched to its stored copy, so only fetched ones are kept
    def merge_transactions(stored, fetched)
      with_id, without_id = fetched.partition { |row| row["transactionId"].present? }
      stored = stored.select { |row| row["transactionId"].present? }

      (stored + with_id).index_by { |row| row["transactionId"] }.values + without_id
    end

    def count_failure(stat, message, openfeed_account, **metadata)
      yield
    rescue *FATAL_ERRORS
      raise
    rescue => e
      stats[stat] += 1
      capture_failure(message, e, openfeed_account, **metadata)
    end

    def capture_failure(message, error, openfeed_account, **metadata)
      openfeed_item.capture_debug_log(message, level: "warn", source: self.class.name, openfeed_account: openfeed_account,
                                      error_class: error.class.name, error: error.message, **metadata)
    end
end
