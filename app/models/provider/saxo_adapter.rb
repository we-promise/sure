class Provider::SaxoAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("SaxoAccount", self)
  declares_connection key: "saxo", name: "Saxo Bank", panel: true,
                      metadata: { region: "Global", kinds: %w[Investment], maturity: :alpha, logo_text: "SX", logo_color: nil, domain: "home.saxo" },
                      lists: {
                        settings_page: %i[active ordered],
                        settings_panel: %i[active ordered],
                        accounts_index: ->(items) { items.active.ordered.includes(:accounts, saxo_accounts: :account_provider) }
                      }

  def self.supported_account_types
    %w[Investment]
  end

  # Without a connection, linking starts Saxo's authorization; with one, the kit's
  # account selection lists its accounts.
  def self.connection_configs(family:)
    return [] if ProviderConnectionStatus.hidden_provider_keys(preview_enabled: Current.user&.preview_features_enabled? == true).include?("saxo")

    items = family.saxo_items.active.with_credentials.ordered.to_a
    return [ connection_config_for(nil) ] if items.empty?

    items.map { |item| connection_config_for(item) }
  end

  def self.connection_config_for(item)
    routes = Rails.application.routes.url_helpers
    path_params = ->(extra) { item ? extra.merge(saxo_item_id: item.id) : extra }

    {
      key: item ? "saxo_#{item.id}" : "saxo",
      name: "Saxo Bank",
      description: I18n.t("saxo_items.description"),
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        item ? routes.select_accounts_saxo_items_path(path_params.call(accountable_type: accountable_type, return_to: return_to)) : routes.new_saxo_item_path
      },
      existing_account_path: ->(account_id) {
        item ? routes.select_existing_account_saxo_items_path(path_params.call(account_id: account_id)) : routes.new_saxo_item_path
      }
    }
  end
  private_class_method :connection_config_for

  def provider_name
    "saxo"
  end

  def item
    provider_account.saxo_item
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_saxo_item_path(item)
  end

  def institution_domain
    "home.saxo"
  end

  def institution_name
    "Saxo Bank"
  end

  def institution_url
    "https://www.home.saxo"
  end
end
