module Account::Linkable
  extend ActiveSupport::Concern

  included do
    # Publication locks the link before touching holdings. Take the same
    # order before dependent destruction nullifies their provider IDs.
    before_destroy(prepend: true) { account_providers.order(:id).lock.load }

    # New generic provider association
    has_many :account_providers, dependent: :destroy

    # Legacy provider associations - kept for backward compatibility during migration
    belongs_to :plaid_account, optional: true
    belongs_to :simplefin_account, optional: true

    # SQL-level mirror of `linked?`. Use this for set-based checks (e.g. bulk
    # `EXISTS`) so both definitions stay in sync. If `linked?` adds a new
    # provider source, update this scope too.
    scope :linked, -> {
      left_outer_joins(:account_providers)
        .where(
          "account_providers.id IS NOT NULL OR accounts.plaid_account_id IS NOT NULL OR accounts.simplefin_account_id IS NOT NULL"
        )
        .distinct
    }
  end

  # A "linked" account gets transaction and balance data from a third party like Plaid or SimpleFin
  def linked?
    account_providers.any? || plaid_account.present? || simplefin_account.present?
  end

  # An "offline" or "unlinked" account is one where the user tracks values and
  # adds transactions manually, without the help of a data provider
  def unlinked?
    !linked?
  end
  alias_method :manual?, :unlinked?

  # Returns the primary provider adapter for this account
  # If multiple providers exist, returns the first one
  def provider
    return nil unless linked?

    @provider ||= account_providers.first&.adapter
  end

  # Returns all provider adapters for this account
  def providers
    @providers ||= account_providers.map(&:adapter).compact
  end

  # Returns the provider adapter for a specific provider type
  def provider_for(provider_type)
    account_provider = account_providers.find_by(provider_type: provider_type)
    account_provider&.adapter
  end

  # Returns the raw provider account record (e.g. EnableBankingAccount) for a specific provider type
  def provider_account_for(provider_type)
    account_providers.find_by(provider_type: provider_type)&.provider
  end

  # Convenience method to get the provider name
  def provider_name
    # Try new system first
    return provider&.provider_name if provider.present?

    # Fall back to legacy system
    return "plaid" if plaid_account.present?
    return "simplefin" if simplefin_account.present?

    nil
  end

  # Check if account is linked to a specific provider (or any of several).
  # Uses the in-memory association when it has been preloaded so list views
  # (e.g. /accounts) don't issue one EXISTS query per rendered account.
  def linked_to?(provider_type)
    linked_to_any_provider_type?(provider_type)
  end

  # Check before detaching holdings: their provider link identifies the last
  # snapshot that covered trades. A provisional ledger needs an explicit total.
  def needs_rebuild_after_plaid_disconnect?
    return false unless accountable_type == "Investment"
    return defer_plaid_materialization? if holdings.exists?

    entries.balance_updates.excluding_scheduled.exists?
  end

  def schedule_plaid_disconnect_rebuild
    schedule_plaid_rebuild do |sync|
      # Active Job normally defers the adapter call beyond the caller's rescue.
      ActiveRecord.after_all_transactions_commit do
        begin
          raise ActiveJob::EnqueueError, "Plaid rebuild refused" unless SyncJob.perform_later(sync)
        rescue => error
          DebugLogEntry.capture(
            category: "provider_sync", level: "error", source: "Account::Linkable", provider_key: "plaid",
            message: "Failed to enqueue a balance rebuild after Plaid disconnect",
            family: family, account: self, metadata: { sync_id: sync.id, error_class: error.class.name }
          )
          sync.with_lock { sync.mark_stale! if sync.pending? }
        end
      end
    end
  rescue => error
    # The failed disconnect restores the link. Log outside its rollback.
    error_class = error.class.name
    Account.current_transaction.after_rollback do
      DebugLogEntry.capture(
        category: "provider_sync", level: "error", source: "Account::Linkable", provider_key: "plaid",
        message: "Failed to schedule a balance rebuild on Plaid disconnect",
        family: family, account: self, account_provider: account_providers.find_by(provider_type: "PlaidAccount"),
        metadata: { error_class: error_class }
      )
    end
    raise
  end

  def schedule_plaid_rebuild(**options, &enqueue)
    # A running job may already have deferred. Keep the joined sync locked
    # through the follow-up request so it cannot finalize in between.
    Account.transaction do
      sync = sync_later(**options, &enqueue)
      sync.request_full_resync_while_running if accountable_type == "Investment" && sync&.syncing?
      sync
    end
  end

  # Plaid can deliver trades before its first usable investment snapshot.
  # A manual reconciliation after unlink is an explicit total, even at zero.
  def awaiting_plaid_investment_anchor?
    return false unless accountable_type == "Investment"
    return false if holdings.exists?

    link = account_providers.find_by(provider_type: "PlaidAccount")
    return true if link && link.provider.provisional_ledger?(link)
    return true if link && unanchored_plaid_activity?

    balance.zero? && !entries.valuations.excluding_scheduled.exists? && !balances.exists? &&
      (linked_to?("PlaidAccount") || (unlinked? && entries.exists?(source: "plaid")))
  end

  # A replacement feed does not carry the original feed's provisional marker.
  # A manual reconciliation alone is not a provider anchor while linked.
  def unanchored_plaid_activity?
    accountable_type == "Investment" && balance.zero? && !holdings.exists? && !balances.exists? &&
      entries.exists?(source: "plaid") && !has_current_anchor? && !has_opening_anchor?
  end

  # Reverse calculation assumes the provider quantities already include
  # every trade. A rejected snapshot can leave newer trades on the ledger.
  def defer_plaid_materialization?
    return false unless accountable_type == "Investment"
    return true if awaiting_plaid_investment_anchor?

    link = account_providers.find_by(provider_type: "PlaidAccount")
    return false unless link

    positions = holdings.where(account_provider: link)
    observed = positions.maximum(:date)
    # A verified cash-only snapshot advances the anchor without adding rows.
    unless observed && positions.where(date: observed).where.not(qty: 0).exists?
      observed = [ observed, link.provider.cash_coverage_date(link) ].compact.max
    end
    # Current quantities can be priced at an earlier close.
    observed = [ observed, link.provider.position_coverage_date(link, observed) ].compact.max
    observed && entries.where(entryable_type: "Trade", source: "plaid", date: (observed.next_day)..Date.current).exists?
  end

  # Whether this account's provider applies the category matcher to imported
  # transactions, and therefore honors `enable_category_matcher`. Add a provider
  # here only once its entry processor checks the toggle; listing one that
  # ignores it shows the user a switch that does nothing.
  CATEGORY_MATCHER_PROVIDER_TYPES = %w[PlaidAccount UpAccount MonobankAccount RedbarkAccount].freeze

  def supports_category_matcher?
    return true if plaid_account.present?

    linked_to_any_provider_type?(CATEGORY_MATCHER_PROVIDER_TYPES)
  end

  # Check if holdings can be deleted
  # If account has multiple providers, returns true only if ALL providers allow deletion
  # This prevents deleting holdings that would be recreated on next sync
  def can_delete_holdings?
    return true if unlinked?

    providers.all?(&:can_delete_holdings?)
  end

  private
    def linked_to_any_provider_type?(provider_types)
      if account_providers.loaded?
        types = Array(provider_types).map(&:to_s)
        account_providers.any? { |account_provider| types.include?(account_provider.provider_type) }
      else
        account_providers.exists?(provider_type: provider_types)
      end
    end
end
