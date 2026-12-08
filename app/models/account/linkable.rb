module Account::Linkable
  extend ActiveSupport::Concern

  included do
    has_many :account_providers, dependent: :destroy

    # SQL-level mirror of `linked?`. Use this for set-based checks (e.g. bulk
    # `EXISTS`) so both definitions stay in sync.
    scope :linked, -> {
      left_outer_joins(:account_providers)
        .where.not(account_providers: { id: nil })
        .distinct
    }
  end

  # A "linked" account gets transaction and balance data from an external data provider
  def linked?
    account_providers.any?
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

  # Returns the raw provider account record for a specific provider type
  def provider_account_for(provider_type)
    account_providers.find_by(provider_type: provider_type)&.provider
  end

  # Convenience method to get the provider name
  def provider_name
    provider&.provider_name
  end

  # Check if account is linked to a specific provider (or any of several).
  # Uses the in-memory association when it has been preloaded so list views
  # (e.g. /accounts) don't issue one EXISTS query per rendered account.
  def linked_to?(provider_type)
    linked_to_any_provider_type?(provider_type)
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
