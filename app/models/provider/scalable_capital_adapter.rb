class Provider::ScalableCapitalAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("ScalableCapitalAccount", self)

  declares_connection key: "scalable_capital", name: "Scalable Capital", panel: { turbo_id: "scalable-capital" },
                      metadata: { region: "EU", kinds: %w[Bank Investment], maturity: :alpha, logo_text: "SC",
                                  logo_color: nil, domain: "scalable.capital" },
                      lists: { settings_page: %i[ordered], accounts_index: nil }

  def provider_name
    "scalable_capital"
  end

  def institution_domain
    Provider::Metadata.for(provider_name)[:domain]
  end

  def institution_name
    I18n.t("scalable_capital_items.accounts.title")
  end

  def item
    provider_account.scalable_capital_item
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_scalable_capital_item_path(item)
  end
end
