class Provider::BunqAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  # Register this adapter with the factory
  Provider::Factory.register("BunqAccount", self)
  declares_connection key: "bunq", name: "Bunq", panel: { shape: :single },
                      metadata: { region: "EU", kinds: %w[Bank], maturity: :beta, logo_text: "BQ", logo_color: "#2563eb", domain: "bunq.com" },
                      lists: {
                        settings_page: ->(items) { items.active.where.not(api_key: [ nil, "" ]).ordered.select(:id) },
                        settings_panel: ->(items) { items.active.where.not(api_key: [ nil, "" ]).ordered },
                        accounts_index: ->(items) { items.active.ordered.with_attached_logo.includes(:bunq_accounts) }
                      }

  # Define which account types this provider supports
  def self.supported_account_types
    # bunq holds money in monetary accounts: bank (current), savings and joint, which
    # behave as depository accounts in Sure. CreditCard and Loan are listed because an
    # overdrawn bunq account is a liability: Provider::Factory filters the provider
    # picker by this list, so leaving them out would give the docs' liability advice no
    # path through the UI.
    %w[Depository CreditCard Loan]
  end

  # Returns connection configurations for this provider
  def self.connection_configs(family:)
    return [] unless family.can_connect_bunq?

    [ {
      key: "bunq",
      name: "Bunq",
      description: "Connect to your bank via Bunq",
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        Rails.application.routes.url_helpers.select_accounts_bunq_items_path(
          accountable_type: accountable_type,
          return_to: return_to
        )
      },
      existing_account_path: ->(account_id) {
        Rails.application.routes.url_helpers.select_existing_account_bunq_items_path(
          account_id: account_id
        )
      }
    } ]
  end

  def provider_name
    "bunq"
  end

  # Build a Bunq provider instance with family-specific credentials
  # @param family [Family] The family to get credentials for (required)
  # @return [Provider::Bunq, nil] Returns nil if credentials are not configured
  def self.build_provider(family: nil)
    return nil unless family.present?

    # Get family-specific credentials
    bunq_item = family.bunq_items.where.not(api_key: nil).first
    return nil unless bunq_item&.credentials_configured?

    Provider::Bunq.new(bunq_item)
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_bunq_item_path(item)
  end

  def item
    provider_account.bunq_item
  end


  def institution_domain
    metadata = provider_account.institution_metadata
    return nil unless metadata.present?

    domain = metadata["domain"]
    url = metadata["url"]

    # Derive domain from URL if missing
    if domain.blank? && url.present?
      begin
        domain = URI.parse(url).host&.gsub(/^www\./, "")
      rescue URI::InvalidURIError
        Rails.logger.warn("Invalid institution URL for Bunq account #{provider_account.id}: #{url}")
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
