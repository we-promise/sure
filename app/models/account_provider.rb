class AccountProvider < ApplicationRecord
  belongs_to :account
  belongs_to :provider, polymorphic: true

  has_many :holdings, dependent: :nullify

  validates :account_id, uniqueness: { scope: :provider_type }
  validates :provider_id, uniqueness: { scope: :provider_type }

  # Linking an account the user ignored during setup is how they take it back.
  after_create :stop_ignoring_provider_account, if: -> { provider.respond_to?(:ignored?) }

  # Returns the provider adapter for this connection
  def adapter
    Provider::Factory.create_adapter(provider, account: account)
  end

  # Convenience method to get provider name
  # Delegates to the adapter for consistency, falls back to underscored provider_type
  def provider_name
    adapter&.provider_name || provider_type.underscore
  end

  private

    # Under the provider's row lock, which reloads it: an ignore! that committed
    # after the provider was loaded is seen, and one still running waits.
    def stop_ignoring_provider_account
      provider.with_lock { provider.update!(ignored: false) if provider.ignored? }
    end
end
