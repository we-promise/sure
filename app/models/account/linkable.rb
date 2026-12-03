module Account::Linkable
  extend ActiveSupport::Concern

  included do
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

  # The provider's name as people know it ("SnapTrade", not "snaptrade"), as
  # its adapter declares it.
  def provider_display_name
    name = provider_name
    Provider::Metadata.for(name)[:name] || name.titleize if name.present?
  end

  # The brand name of the provider that wrote a record made at `time`, where
  # that is certain: the account's only link was already in place by then.
  # Nil with two links, or with a link made later, since that link may have
  # replaced the provider that wrote the record.
  def provider_display_name_at(time)
    linked_at = sole_link_created_at
    provider_display_name if linked_at && linked_at <= time
  end

  # Check if account is linked to a specific provider
  def linked_to?(provider_type)
    account_providers.exists?(provider_type: provider_type)
  end

  # Whether this account's provider applies the category matcher to imported
  # transactions, and therefore honors `enable_category_matcher`. Add a provider
  # here only once its entry processor checks the toggle; listing one that
  # ignores it shows the user a switch that does nothing.
  CATEGORY_MATCHER_PROVIDER_TYPES = %w[PlaidAccount UpAccount MonobankAccount RedbarkAccount].freeze

  def supports_category_matcher?
    return true if plaid_account.present?

    account_providers.exists?(provider_type: CATEGORY_MATCHER_PROVIDER_TYPES)
  end

  # Check if holdings can be deleted
  # If account has multiple providers, returns true only if ALL providers allow deletion
  # This prevents deleting holdings that would be recreated on next sync
  def can_delete_holdings?
    return true if unlinked?

    providers.all?(&:can_delete_holdings?)
  end

  private
    # Legacy Plaid and SimpleFIN links are only ever set when the account is
    # created, so that is when they were made.
    def sole_link_created_at
      linked_at = account_providers.map(&:created_at)
      linked_at << created_at if plaid_account_id.present?
      linked_at << created_at if simplefin_account_id.present?
      linked_at.first if linked_at.one?
    end
end
