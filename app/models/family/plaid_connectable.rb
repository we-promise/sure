module Family::PlaidConnectable
  extend ActiveSupport::Concern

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

  # The family's key sets this user may link with in the region.
  def plaid_credentials_usable_by(user, region:)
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

    public_token_response = plaid_for(region, plaid_credential).exchange_public_token(public_token)

    plaid_item = plaid_items.create!(
      name: item_name,
      plaid_id: public_token_response.item_id,
      access_token: public_token_response.access_token,
      plaid_region: region,
      institution_id: institution_id,
      plaid_credential: plaid_credential,
      owner: Current.user
    )

    plaid_item.sync_later

    plaid_item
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
end
