class Provider::OpenfeedAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("OpenfeedAccount", self)
  declares_connection key: "openfeed", name: "openfeed", panel: { shape: :single },
                      metadata: { region: "AU", kinds: %w[Bank], maturity: :alpha, logo_text: "OF", domain: "openfeed.au" },
                      lists: { settings_page: ->(items) { items.active.with_credentials.ordered.select(:id) } }

  def self.supported_account_types
    %w[Depository CreditCard Loan]
  end

  def self.build_provider(family: nil)
    return nil unless family.present?

    family.openfeed_items.active.with_credentials.ordered.first&.openfeed_provider
  end

  def provider_name
    "openfeed"
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_openfeed_item_path(item)
  end

  def item
    provider_account.openfeed_item
  end

  def institution_name
    provider_account.institution_metadata&.dig("name")
  end
end
