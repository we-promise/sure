class AccountProvider < ApplicationRecord
  belongs_to :account
  belongs_to :provider, polymorphic: true

  # The SimpleFIN links of the given accounts whose stored holdings payload
  # says the account holds nothing: an explicit [], or records that are each
  # an empty position, as
  # SimplefinAccount::Investments::HoldingsProcessor#payload_closes_positions?
  # reads them.
  # The processor closes the positions with zero rows, but a calculated or
  # manual row holding a day's slot keeps it from writing one, so the
  # payload has to be read as well. It is encrypted at rest, so this runs in
  # Ruby, not in SQL.
  #
  # A closure the processor applied stands until a later payload saves a
  # position (holdings_closed_on): one that could not be read replaces the
  # payload but saves nothing, and its provider's latest rows are still the
  # positions that closed.
  def self.closed_by_payload(account_ids)
    where(account_id: account_ids, provider_type: "SimplefinAccount").includes(:provider).filter_map do |link|
      next unless link.provider

      link.id if link.provider.holdings_closed_on.present? ||
        SimplefinAccount::Investments::HoldingsProcessor.new(link.provider).payload_closes_positions?
    end
  end

  has_many :holdings, dependent: :nullify

  validates :account_id, uniqueness: { scope: :provider_type }
  validates :provider_id, uniqueness: { scope: :provider_type }

  validate :financekit_has_exclusive_writer, if: -> { new_record? || will_save_change_to_account_id? || will_save_change_to_provider_id? || will_save_change_to_provider_type? }

  # When unlinking a CoinStats account, also destroy the CoinstatsAccount record
  # so it doesn't remain orphaned and count as "needs setup".
  # Other providers may legitimately enter a "needs setup" state.
  after_destroy :destroy_coinstats_provider_account, if: :coinstats_provider?

  # An on-chain tracking row IS the link: unlike a bank connection there is
  # nothing to reconnect to and nothing worth keeping. Left behind by a generic
  # unlink it stops syncing, because the syncer only reads linked rows, while
  # its partial unique index still holds the (item, chain, address, asset) slot
  # — so linking that same asset again would collide with a row nothing shows.
  # The Sure account and its holdings are untouched and carry on as manual.
  after_destroy :destroy_onchain_provider_account, if: :onchain_provider?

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

    def financekit_has_exclusive_writer
      # belongs_to :account already reports a missing account; bail out rather
      # than dereference it below.
      return if account.nil?
      # Every provider link takes the same canonical-account lock. This closes
      # the race between FinanceKit mapping and another provider's setup flow.
      Account.where(id: account_id).lock.pick(:id)
      others = self.class.where(account_id: account_id).where.not(id: id)
      conflict = provider_type == "FinancekitAccountLineage" ? others.exists? : others.where(provider_type: "FinancekitAccountLineage").exists?
      errors.add(:account, "already has an exclusive FinanceKit publisher") if conflict
      if provider_type == "FinancekitAccountLineage" && provider&.family_id != account.family_id
        errors.add(:account, "must belong to the FinanceKit enrollment family")
      end
    end

    def coinstats_provider?
      provider_type == "CoinstatsAccount"
    end

    def destroy_coinstats_provider_account
      provider&.destroy
    end

    def onchain_provider?
      provider_type == "OnchainWalletAccount"
    end

    def destroy_onchain_provider_account
      # Skipped only when the row is the one destroying this link, through its
      # own dependent: :destroy — answering that by destroying the row again
      # would go round in circles. The account destroys this link by association
      # too, and there the row must follow: a guard reading nothing but
      # `destroyed_by_association` could not tell the two apart, and left the
      # row behind with no account to track.
      return if destroyed_by_association&.active_record == OnchainWalletAccount

      provider&.destroy
    end
end
