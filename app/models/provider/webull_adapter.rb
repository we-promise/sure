class Provider::WebullAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("WebullAccount", self)
  declares_connection key: "webull", name: "Webull", panel: true,
                      metadata: { region: "US", kinds: %w[Investment], maturity: :alpha, logo_text: "WB", domain: "webull.com" },
                      lists: {
                        settings_page: %i[active ordered],
                        settings_panel: ->(items) { items.active.ordered.includes(:syncs, :webull_accounts) },
                        accounts_index: ->(items) { items.ordered.with_attached_logo.includes(:accounts, webull_accounts: :account_provider) }
                      }

  def self.supported_account_types
    %w[Investment]
  end

  def self.connection_configs(family:)
    return [] unless family.can_connect_webull?

    [ {
      key: "webull",
      name: "Webull",
      description: I18n.t("webull_items.provider_connection.description"),
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        Rails.application.routes.url_helpers.select_accounts_webull_items_path(
          accountable_type: accountable_type,
          return_to: return_to
        )
      },
      existing_account_path: ->(account_id) {
        Rails.application.routes.url_helpers.select_existing_account_webull_items_path(
          account_id: account_id
        )
      }
    } ]
  end

  def provider_name
    "webull"
  end

  def self.build_provider(family: nil, webull_item_id: nil)
    return nil unless family.present?

    WebullItem.resolve_for(family: family, webull_item_id: webull_item_id)&.webull_provider
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_webull_item_path(item)
  end

  def item
    provider_account.webull_item
  end
end
