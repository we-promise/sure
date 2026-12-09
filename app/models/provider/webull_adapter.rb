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
      description: "Connect your Webull brokerage account",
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

  def can_delete_holdings?
    false
  end

  def institution_domain
    metadata = provider_account.institution_metadata
    return nil unless metadata.present?

    domain = metadata["domain"]
    url = metadata["url"]

    if domain.blank? && url.present?
      begin
        domain = URI.parse(url).host&.gsub(/^www\./, "")
      rescue URI::InvalidURIError
        Rails.logger.warn("Invalid institution URL for Webull account #{provider_account.id}: #{url}")
      end
    end

    domain
  end

  def institution_name
    metadata = provider_account.institution_metadata
    return nil unless metadata.present?

    metadata["name"] || item&.institution_name
  end

  def institution_url
    metadata = provider_account.institution_metadata
    return nil unless metadata.present?

    metadata["url"] || item&.institution_url
  end

  def institution_color
    item&.institution_color
  end
end
