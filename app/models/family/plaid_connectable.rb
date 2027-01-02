module Family::PlaidConnectable
  extend ActiveSupport::Concern

  # Raised when a key set is edited, deleted or moved to another family while a
  # public token is exchanged with it, or when the user linking with it moved
  # to another family or lost the right to use it meanwhile.
  PlaidCredentialChangedError = Class.new(StandardError)

  # What an access token is bound to, plus the family its item is saved in.
  PLAID_CREDENTIAL_TOKEN_ATTRIBUTES = %w[family_id client_id plaid_region environment].freeze

  included do
    has_many :plaid_items, dependent: :destroy
    # Declared after plaid_items so that destroying a family removes each item
    # at Plaid while the keys it was linked with still exist.
    has_many :plaid_credentials, dependent: :destroy
  end

  def can_connect_plaid_us?
    plaid_instance_keys?(:us) || plaid_credentials.us.exists?
  end

  # If Plaid provider is configured and user is in the EU region
  def can_connect_plaid_eu?
    (plaid_instance_keys?(:eu) || plaid_credentials.eu.exists?) && self.eu?
  end

  def plaid_instance_keys?(region)
    plaid(region).present?
  end

  # The family's key sets this user may link with in the region. EU keys only
  # link for a family in the EU, as with can_connect_plaid_eu?, so a family
  # that moved out keeps its EU sets without linking new banks with them.
  # Its items keep syncing: they use their own set, not this list.
  def plaid_credentials_usable_by(user, region:)
    return plaid_credentials.none if region.to_s == "eu" && !eu?

    plaid_credentials.where(plaid_region: region).usable_by(user).ordered
  end

  # `institution_id` is optional because it only became available to callers once
  # Link's institution metadata was threaded through. Until then the column was
  # populated during the first sync, by PlaidItem#upsert_plaid_institution_snapshot!.
  # Persisting it here closes the window where a freshly linked item is invisible
  # to the duplicate-connection check in PlaidItemsController -- the item most
  # likely to be re-linked by mistake is the one that was just added.
  #
  # A public token can only be exchanged with the keys whose link token Link was
  # opened with, so `plaid_credential` must be the set used for that link token.
  def create_plaid_item!(public_token:, item_name:, region:, institution_id: nil, plaid_credential: nil)
    if plaid_credential && plaid_credential.plaid_region != region.to_s
      raise ArgumentError, "Plaid credential #{plaid_credential.id} is not for the #{region} region"
    end

    provider = plaid_for(region, plaid_credential)
    exchanged_with = plaid_credential&.attributes&.slice(*PLAID_CREDENTIAL_TOKEN_ATTRIBUTES)
    public_token_response = provider.exchange_public_token(public_token)

    # The set is locked after the Plaid call, not during it. Editing or
    # deleting a set, and moving it with its owner to another family, check
    # whether it is in use under the same lock, so they either see this item
    # or changed the set first, which is checked here.
    plaid_item = transaction do
      if plaid_credential
        # The user's row before the set, the order User#transfer_to_family!
        # takes them in. The insert needs a key-share lock on the user's row
        # for owner_id, so holding the set first could deadlock with a
        # transfer that holds the user and waits for the set.
        linking_user = User.lock("FOR KEY SHARE").find_by(id: Current.user.id) if Current.user
        plaid_credential = PlaidCredential.lock.find_by(id: plaid_credential.id)
        raise PlaidCredentialChangedError unless plaid_credential&.attributes&.slice(*PLAID_CREDENTIAL_TOKEN_ATTRIBUTES) == exchanged_with

        # Current.user was loaded before the exchange, and the item's owner
        # check reads it, so the locked row is what says whether the user is
        # still in this family and may still use the set. A set someone else
        # owns stays here when the user moves to another family.
        if Current.user && !plaid_credential_still_usable_by?(linking_user, plaid_credential)
          raise PlaidCredentialChangedError
        end
      end

      plaid_items.create!(
        name: item_name,
        plaid_id: public_token_response.item_id,
        access_token: public_token_response.access_token,
        plaid_region: region,
        institution_id: institution_id,
        plaid_credential: plaid_credential,
        owner: Current.user
      )
    end

    plaid_item.sync_later

    plaid_item
  rescue PlaidCredentialChangedError, ActiveRecord::Deadlocked
    # Unless the item was saved (sync_later can deadlock too), nothing holds
    # the new access token, so the Item is removed at Plaid: the set or the
    # user changed, so no item may use it, or a deadlock rolled the save back
    # (Family#destroy, for one, deletes a family's sets before its users).
    provider.remove_item(public_token_response.access_token) unless plaid_item
    raise
  end

  def get_link_token(webhooks_url:, redirect_url:, accountable_type: nil, region: :us, access_token: nil, account_selection_enabled: false, plaid_credential: nil)
    provider = plaid_for(region, plaid_credential)
    return nil unless provider

    provider.get_link_token(
      user_id: self.id,
      webhooks_url: webhooks_url,
      redirect_url: redirect_url,
      accountable_type: accountable_type,
      access_token: access_token,
      account_selection_enabled: account_selection_enabled
    ).link_token
  end

  private
    def plaid(region)
      Provider::Registry.plaid_provider_for_region(region)
    end

    def plaid_for(region, plaid_credential)
      plaid_credential ? plaid_credential.provider : plaid(region)
    end

    def plaid_credential_still_usable_by?(user, plaid_credential)
      user&.family_id == id &&
        plaid_credentials_usable_by(user, region: plaid_credential.plaid_region).exists?(plaid_credential.id)
    end
end
