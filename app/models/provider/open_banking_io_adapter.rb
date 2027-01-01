# frozen_string_literal: true

class Provider::OpenBankingIoAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("OpenBankingIoAccount", self)
  declares_connection key: "open_banking_io", name: "open-banking.io", panel: true,
                      metadata: { region: "EU", kinds: %w[Bank], maturity: :beta, logo_text: "OB", logo_color: "#0f766e", domain: "open-banking.io" },
                      lists: { settings_page: %i[active ordered], settings_panel: %i[active ordered] }

  def self.supported_account_types
    %w[Depository CreditCard Loan]
  end

  def self.connection_configs(family:)
    family.open_banking_io_items.active.ordered.map do |item|
      {
        key: "open_banking_io_#{item.id}",
        name: item.name,
        description: I18n.t("providers.open_banking_io.description"),
        can_connect: true,
        new_account_path: ->(accountable_type, return_to) {
          Rails.application.routes.url_helpers.select_accounts_open_banking_io_items_path(
            open_banking_io_item_id: item.id, accountable_type: accountable_type, return_to: return_to
          )
        },
        existing_account_path: ->(account_id) {
          Rails.application.routes.url_helpers.select_existing_account_open_banking_io_items_path(
            open_banking_io_item_id: item.id, account_id: account_id
          )
        }
      }
    end
  end

  def provider_name
    "open_banking_io"
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_open_banking_io_item_path(item)
  end

  def item
    provider_account.open_banking_io_item
  end

  def institution_name
    provider_account.institution_metadata&.dig("name")
  end
end
