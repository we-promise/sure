# frozen_string_literal: true

class Provider::CoverflexAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("CoverflexAccount", self)
  declares_connection key: "coverflex", name: "Coverflex", panel: true,
                      metadata: { region: "EU", kinds: %w[Meals Compensation], maturity: :alpha, logo_text: "CF", logo_color: "#312e81", domain: "coverflex.com" },
                      lists: {
                        settings_page: %i[active ordered],
                        settings_panel: ->(items) { items.active.ordered.includes(:syncs, :coverflex_accounts) },
                        accounts_index: ->(items) { items.ordered.includes(:coverflex_accounts, :accounts) }
                      }

  def self.supported_account_types
    %w[Depository]
  end

  def self.connection_configs(family:)
    return [] unless family.can_connect_coverflex?

    family.coverflex_items.active.with_credentials.ordered.map do |coverflex_item|
      path_params = ->(extra = {}) { extra.merge(coverflex_item_id: coverflex_item.id) }

      {
        key: "coverflex_#{coverflex_item.id}",
        name: coverflex_item.name,
        description: I18n.t("providers.coverflex.description"),
        can_connect: true,
        new_account_path: ->(accountable_type, return_to) {
          Rails.application.routes.url_helpers.select_accounts_coverflex_items_path(
            path_params.call(accountable_type: accountable_type, return_to: return_to)
          )
        },
        existing_account_path: ->(account_id) {
          Rails.application.routes.url_helpers.select_existing_account_coverflex_items_path(
            path_params.call(account_id: account_id)
          )
        }
      }
    end
  end

  def provider_name
    "coverflex"
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_coverflex_item_path(item)
  end

  def item
    provider_account.coverflex_item
  end

  def institution_domain
    "coverflex.com"
  end

  def institution_name
    I18n.t("providers.coverflex.name")
  end

  def institution_url
    "https://www.coverflex.com"
  end

  def institution_color
    "#312e81"
  end
end
