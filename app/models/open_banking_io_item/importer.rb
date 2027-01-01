# frozen_string_literal: true

class OpenBankingIoItem::Importer
  # Banks book some transactions weeks late, and under an earlier date.
  OVERLAP = 90.days

  def initialize(open_banking_io_item, open_banking_io_provider: open_banking_io_item.open_banking_io_provider)
    @item = open_banking_io_item
    @provider = open_banking_io_provider
  end

  def import
    refresh_from_banks
    reported_accounts = provider.get_accounts
    item.update!(status: :good)

    accounts_failed = reported_accounts.count { |account_data| !import_account(account_data) }

    available_ids = reported_accounts.pluck("id")
    available, missing = item.visible_linked_accounts.partition { |account| available_ids.include?(account.account_id) }
    transactions_failed = available.count { |account| !import_transactions(account) }
    disconnected, connected = available.partition { |account| account.needs_reconnect? || refresh_failures[account.account_id] == "reconnect_needed" }

    {
      success: accounts_failed.zero? && transactions_failed.zero?,
      accounts_failed: accounts_failed,
      transactions_failed: transactions_failed,
      accounts_missing: missing.size,
      reconnect_needed: disconnected.size,
      refresh_failed: connected.count { |account| refresh_failures.key?(account.account_id) },
      payment_required: payment_required
    }
  rescue Provider::OpenBankingIo::AuthenticationError
    item.update!(status: :requires_update)
    raise
  end

  private

    attr_reader :item, :provider, :payment_required, :refresh_failures, :unreachable

    # Without fresh data the sync goes on with what open-banking.io already holds.
    def refresh_from_banks
      @payment_required = false
      @refresh_failures = {}
      account_ids = item.visible_linked_accounts.pluck(:account_id)
      return if account_ids.empty?

      # In a new order each time, so an account that is slow every time cannot keep the same ones waiting.
      failures = provider.refresh(account_ids.shuffle)
      return if failures.empty?

      @refresh_failures = failures.to_h { |failure| failure.values_at("accountId", "reason") }
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Some banks could not be refreshed",
        source: self.class.name,
        provider_key: "open_banking_io",
        family: item.family,
        metadata: { open_banking_io_item_id: item.id, failures: failures.map { |failure| failure.slice("accountId", "reason", "bankErrorCode") } }
      )
    rescue Provider::OpenBankingIo::AuthenticationError
      raise
    rescue Provider::OpenBankingIo::Error => e
      @payment_required = e.is_a?(Provider::OpenBankingIo::PaymentRequiredError)
      @refresh_failures = account_ids.index_with(e.error_type.to_s) unless payment_required
      item.capture_error("Failed to refresh from the banks", e, error_type: e.error_type)
    end

    def import_account(account_data)
      item.open_banking_io_accounts.find_or_initialize_by(account_id: account_data["id"]).upsert_open_banking_io_snapshot!(account_data)
      true
    rescue => e
      item.capture_error("Failed to import account", e, account_id: account_data["id"])
      false
    end

    def import_transactions(open_banking_io_account)
      return false if unreachable

      transactions = provider.get_transactions(open_banking_io_account.account_id, from: start_date_for(open_banking_io_account))
      open_banking_io_account.update!(raw_transactions_payload: transactions)
      true
    rescue Provider::OpenBankingIo::AuthenticationError
      raise
    rescue => e
      # Waiting out the same timeout or rate limit for every account would hold up other syncs.
      @unreachable = e.try(:error_type).in?(%i[network_error rate_limited])
      item.capture_error("Failed to import transactions", e, open_banking_io_account: open_banking_io_account)
      false
    end

    # From this link's newest entry, so a replaced account gets its own history. Nil reads all of it.
    def start_date_for(open_banking_io_account)
      newest = open_banking_io_account.account.entries
        .where(source: "open_banking_io", created_at: open_banking_io_account.account_provider.created_at..)
        .maximum(:date)
      return item.sync_start_date unless newest

      [ [ newest, Date.current ].min - OVERLAP, item.sync_start_date ].compact.max
    end
end
