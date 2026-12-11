class Provider::PluggyAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  # Register this adapter with the factory
  Provider::Factory.register("PluggyAccount", self)

  declares_connection key: "pluggy", name: "Pluggy", panel: { auto_open: "pluggy" },
                      metadata: { region: "BR", kinds: %w[Bank Investment], maturity: :alpha, logo_text: "Py", logo_color: "#16a34a", domain: "pluggy.ai" },
                      lists: {
                        settings_page: %i[active ordered],
                        # Grouped by the person who connected them, newest first.
                        settings_panel: ->(items) { items.active.includes(:owner, :syncs, :pluggy_accounts).order(:owner_id, created_at: :desc) },
                        accounts_index: ->(items) { items.ordered.with_attached_logo.includes(:syncs, :pluggy_accounts) }
                      }

  # The account types a Pluggy account can be set up as.
  def self.supported_account_types
    %w[Depository CreditCard Loan Investment]
  end

  # A Pluggy connection is one bank, connected in Settings → Bank sync, so a
  # new account gets a single entry that leads there. Linking an existing
  # account needs to know which bank, so that picker gets one entry per
  # connection with credentials.
  def self.connection_configs(family:)
    return [] unless family.can_connect_pluggy?

    pluggy_items = family.pluggy_items.active.with_credentials.ordered.to_a
    return [ new_account_config.merge(existing_account_path: existing_account_path_for(nil)) ] if pluggy_items.empty?

    [ new_account_config ] + pluggy_items.map { |pluggy_item| existing_account_config_for(pluggy_item) }
  end

  def self.new_account_config
    {
      key: "pluggy",
      name: I18n.t("pluggy_items.provider_connection.default_name"),
      description: I18n.t("pluggy_items.provider_connection.default_description"),
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        Rails.application.routes.url_helpers.select_accounts_pluggy_items_path(
          accountable_type: accountable_type,
          return_to: return_to
        )
      }
    }
  end

  def self.existing_account_config_for(pluggy_item)
    {
      key: "pluggy_#{pluggy_item.id}",
      name: I18n.t("pluggy_items.provider_connection.name", name: pluggy_item.name),
      description: I18n.t("pluggy_items.provider_connection.description", name: pluggy_item.name),
      can_connect: true,
      existing_account_path: existing_account_path_for(pluggy_item)
    }
  end

  def self.existing_account_path_for(pluggy_item)
    ->(account_id) {
      Rails.application.routes.url_helpers.select_existing_account_pluggy_items_path(
        { account_id: account_id, pluggy_item_id: pluggy_item&.id }.compact
      )
    }
  end

  def provider_name
    "pluggy"
  end

  # Build a Pluggy provider instance with family-specific credentials
  # @param family [Family] The family to get credentials for (required)
  # @return [PluggyItem::Provider, nil] Returns nil if credentials are not configured
  def self.build_provider(family: nil)
    return nil unless family.present?

    # Get family-specific credentials
    pluggy_item = family.pluggy_items.active.with_credentials.ordered.first
    return nil unless pluggy_item

    PluggyItem::Provider.new(pluggy_item)
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_pluggy_item_path(item)
  end

  def item
    provider_account.pluggy_item
  end


  # An account's own institution metadata, when Pluggy gives any, else its
  # connection's bank (PluggyItem::Importer#institution_attributes), else
  # the connection's name.
  def institution_domain
    metadata = provider_account.institution_metadata.presence || {}

    domain = metadata["domain"].presence || item&.institution_domain
    url = metadata["url"]

    # Derive domain from URL if missing
    if domain.blank? && url.present?
      begin
        domain = URI.parse(url).host&.gsub(/^www\./, "")
      rescue URI::InvalidURIError
        Rails.logger.warn("Invalid institution URL for Pluggy account #{provider_account.id}: #{url}")
      end
    end

    domain
  end

  def institution_name
    (provider_account.institution_metadata.presence || {})["name"].presence || item&.institution_name.presence || item&.name
  end

  def institution_url
    (provider_account.institution_metadata.presence || {})["url"].presence || item&.institution_url
  end

  def institution_color
    item&.institution_color
  end

  # The bank's icon on Pluggy's CDN, which Sure shows when the account has no
  # logo of its own: the connector's for a Pluggy Connect item, and for a Meu
  # Pluggy item, whose connector is Meu Pluggy, the icon of the bank its code
  # names (PluggyItem::Bank).
  def logo_url
    metadata_logo = (provider_account.institution_metadata.presence || {})["logo"].presence
    return metadata_logo if metadata_logo
    return unless item

    if item.reconnectable?
      item.raw_institution_payload["imageUrl"].presence
    else
      PluggyItem::Bank.icon_url_for(item.institution_domain)
    end
  end
end
