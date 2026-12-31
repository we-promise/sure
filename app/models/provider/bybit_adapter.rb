# frozen_string_literal: true

class Provider::BybitAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("BybitAccount", self)
  declares_connection key: "bybit", name: "Bybit", panel: true,
                      metadata: { region: "Global", kinds: %w[Crypto], maturity: :beta, logo_text: "BY", logo_color: "#F7A600", domain: "bybit.com" },
                      lists: {
                        settings_page: %i[active ordered],
                        settings_panel: %i[active ordered],
                        accounts_index: ->(items) { items.ordered.with_attached_logo.includes(:bybit_accounts, :accounts) }
                      }

  def self.supported_account_types
    %w[Crypto]
  end

  def self.connection_configs(family:)
    return [] unless family.can_connect_bybit?

    items = credentialed_items(family)
    return [ connection_config_for(nil) ] if items.empty?

    items.map { |item| connection_config_for(item) }
  end

  def self.build_provider(family: nil, bybit_item_id: nil)
    return nil unless family.present?

    resolve_bybit_item(family, bybit_item_id)&.bybit_provider
  end

  # The family's connections that can sign requests, newest first.
  def self.credentialed_items(family)
    family.bybit_items.active.credentials_configured.ordered.select(&:credentials_configured?)
  end

  # The connection an account flow is for: the one named, or the only one.
  def self.resolve_bybit_item(family, bybit_item_id)
    items = credentialed_items(family)
    return items.find { |item| item.id.to_s == bybit_item_id.to_s } if bybit_item_id.present?

    items.first if items.one?
  end

  def provider_name
    "bybit"
  end

  def sync_path
    return unless item

    Rails.application.routes.url_helpers.sync_bybit_item_path(item)
  end

  def item
    provider_account.bybit_item
  end

  def can_delete_holdings?
    false
  end

  def institution_domain
    institution_metadata_value("domain")
  end

  def institution_name
    institution_metadata_value("name")
  end

  def institution_url
    institution_metadata_value("url")
  end

  def institution_color
    institution_metadata_value("color")
  end

  def self.connection_config_for(bybit_item)
    path_params = ->(extra = {}) { bybit_item.present? ? extra.merge(bybit_item_id: bybit_item.id) : extra }

    {
      key: bybit_item.present? ? "bybit_#{bybit_item.id}" : "bybit",
      name: bybit_item.present? ? I18n.t("bybit_items.provider_connection.name", name: bybit_item.name) : I18n.t("bybit_items.provider_connection.default_name"),
      description: bybit_item.present? ? I18n.t("bybit_items.provider_connection.description", name: bybit_item.name) : I18n.t("bybit_items.provider_connection.default_description"),
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        Rails.application.routes.url_helpers.select_accounts_bybit_items_path(
          path_params.call(accountable_type: accountable_type, return_to: return_to)
        )
      },
      existing_account_path: ->(account_id) {
        Rails.application.routes.url_helpers.select_existing_account_bybit_items_path(path_params.call(account_id: account_id))
      }
    }
  end
  private_class_method :connection_config_for

  private

    def institution_metadata_value(key)
      metadata = provider_account.institution_metadata || {}
      metadata[key] || item&.public_send("institution_#{key}")
    end
end
