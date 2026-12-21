# frozen_string_literal: true

class PluggyItem < ProviderItem
  include Provided, Encryptable, DestroyableLater, ProviderItemOwnable

  # Pluggy's connector for data shared from the user's own Meu Pluggy account.
  MEU_PLUGGY_CONNECTOR_ID = 200

  # Execution statuses Pluggy ends an update with when only the user can clear
  # them: new credentials, an MFA code, an action at the bank or consent given
  # again (docs.pluggy.ai/docs/item-lifecycle). Connection and site errors are
  # left out: Pluggy retries those itself.
  USER_ACTION_EXECUTION_STATUSES = %w[
    INVALID_CREDENTIALS INVALID_CREDENTIALS_MFA USER_INPUT_TIMEOUT
    ACCOUNT_LOCKED ACCOUNT_NEEDS_ACTION ACCOUNT_CREDENTIALS_RESET
    USER_AUTHORIZATION_PENDING USER_AUTHORIZATION_NOT_GRANTED USER_AUTHORIZATION_REVOKED
  ].freeze

  # One client id and secret reads every item its Pluggy application created,
  # so a member adding one could reach connections that are not theirs.
  credential_scope :tenant_wide

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :client_id, deterministic: true
    encrypts :client_secret, deterministic: true
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  # The add form's choice of one of the user's own connections to copy the
  # client id and secret from; never stored.
  attr_accessor :credentials_from

  normalizes :pluggy_item_id, with: ->(value) { value.strip.presence }

  validates :name, presence: true
  validates :client_id, presence: true, on: :create
  validates :client_secret, presence: true, on: :create

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :pluggy_accounts, dependent: :destroy

  before_destroy :delete_upstream_item
  # The connector read for the old Item ID says nothing about the new one:
  # until the next import reads it, the connection is neither reconnectable
  # nor deleted at Pluggy with the connection. The column is written even
  # when this copy loaded it empty, since an import may have saved the old
  # item's connector since (PluggyItem::Importer#record_institution!).
  before_update :forget_connector, if: :will_save_change_to_pluggy_item_id?
  has_many :accounts, through: :pluggy_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  scope :with_credentials, -> { where.not(client_id: [ nil, *BLANK_TOKEN_SENTINELS ]).where.not(client_secret: [ nil, *BLANK_TOKEN_SENTINELS ]) }
  # The connections a user may copy the client id and secret from.
  scope :credential_sources_for, ->(user) { active.with_credentials.owned_by(user) }

  # The family's credentialed connection with this id, or its only one.
  def self.resolve_for(family:, pluggy_item_id: nil)
    normalized_id = pluggy_item_id.to_s.strip.presence
    return family.pluggy_items.active.with_credentials.find_by(id: normalized_id) if normalized_id.present?

    credentialed_items = family.pluggy_items.active.with_credentials.ordered
    credentialed_items.first if credentialed_items.one?
  end

  # Called by ProviderItem::Syncer.
  def import_latest_pluggy_data(sync_start_date: nil)
    unless credentials_configured?
      Rails.logger.error "PluggyItem #{id} - Cannot import: provider credentials not configured"
      raise StandardError, I18n.t("pluggy_items.errors.provider_not_configured")
    end

    PluggyItem::Importer.new(self, pluggy_provider: pluggy_provider, sync_start_date: sync_start_date).import
  end

  # Processes the linked accounts the user still shows, after the import.
  def process_accounts
    return [] if pluggy_accounts.empty?

    # Investments go last: their cash is settled against the bank accounts'
    # transactions (PluggyAccount::Investments::CashRouter), which have to be
    # in first.
    linked = pluggy_accounts.joins(:account).merge(Account.visible).includes(account_provider: :account)
      .sort_by { |pluggy_account| pluggy_account.account_type.to_s.casecmp?("investment") ? 1 : 0 }
    linked.map do |pluggy_account|
      result = PluggyAccount::Processor.new(pluggy_account).process
      # Processor#process returns `{ error: }` for an account-level failure
      # instead of raising; count it as a failure so the sync reports it.
      if result.is_a?(Hash) && result.key?(:error)
        { pluggy_account_id: pluggy_account.id, success: false, error: result[:error] }
      else
        { pluggy_account_id: pluggy_account.id, success: true, result: result }
      end
    rescue => e
      Rails.logger.error "PluggyItem #{id} - Failed to process account #{pluggy_account.id}: #{e.message}"
      { pluggy_account_id: pluggy_account.id, success: false, error: e.message }
    end
  end

  # Schedule sync jobs for all linked accounts
  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    return [] if accounts.empty?

    accounts.visible.map do |account|
      account.sync_later(
        parent_sync: parent_sync,
        window_start_date: window_start_date,
        window_end_date: window_end_date
      )
      { account_id: account.id, success: true }
    rescue => e
      Rails.logger.error "PluggyItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Pluggy account sync could not be scheduled",
        source: self.class.name,
        provider_key: "pluggy",
        family: family,
        account: account,
        metadata: { pluggy_item_id: id, error_class: e.class.name, error: e.message }
      )
      { account_id: account.id, success: false, error: e.message }
    end
  end

  def upsert_pluggy_snapshot!(accounts_snapshot)
    assign_attributes(
      raw_payload: accounts_snapshot
    )

    save!
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  # Linked accounts (have AccountProvider association)
  def linked_pluggy_accounts
    pluggy_accounts.joins(:account_provider)
  end

  # Unlinked accounts (no AccountProvider association)
  def unlinked_pluggy_accounts
    pluggy_accounts.left_joins(:account_provider).where(account_providers: { id: nil })
  end

  def sync_status_summary
    total_accounts = total_accounts_count
    linked_count = linked_accounts_count
    unlinked_count = unlinked_accounts_count

    if total_accounts == 0
      I18n.t("pluggy_items.sync_status.no_accounts")
    elsif unlinked_count == 0
      I18n.t("pluggy_items.sync_status.synced", count: linked_count)
    else
      I18n.t("pluggy_items.sync_status.synced_with_setup", linked: linked_count, unlinked: unlinked_count)
    end
  end

  def linked_accounts_count
    pluggy_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    pluggy_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).count
  end

  def total_accounts_count
    pluggy_accounts.count
  end

  def institution_display_name
    institution_name.presence || institution_domain.presence || name
  end

  def connected_institutions
    pluggy_accounts.includes(:account)
                  .where.not(institution_metadata: nil)
                  .map { |acc| acc.institution_metadata }
                  .uniq { |inst| inst["name"] || inst["institution_name"] }
  end

  def institution_summary
    institutions = connected_institutions
    case institutions.count
    when 0
      I18n.t("pluggy_items.institution_summary.none")
    else
      I18n.t("pluggy_items.institution_summary.count", count: institutions.count)
    end
  end

  # A connection still under a default name takes its bank's. Whose bank it
  # is cannot be told from who added it (an admin adds a household member's),
  # so the person's name is left to the form. A name the user typed is kept.
  def name_after_institution!
    return if institution_name.blank?
    return unless name.in?(self.class.default_names)

    update!(name: institution_name)
  end

  def self.default_names
    I18n.available_locales.flat_map do |locale|
      [ I18n.t("pluggy_items.default_connection_name", locale: locale, default: nil),
        I18n.t("pluggy_items.provider_panel.default_connection_name", locale: locale, default: nil) ]
    end.compact.uniq
  end

  def credentials_configured?
    client_id.present? && client_secret.present?
  end

  def client_user_id
    "pluggy_#{family_id}"
  end

  # Whether an upstream item (Provider::Pluggy.get_item response) may be
  # attached to this record. Widget-created items carry this family's
  # client_user_id. Meu Pluggy items, which free personal use creates by
  # authorizing the MeuPluggy connector in the Pluggy dashboard, carry no
  # clientUserId at all: only the owner of these developer credentials can
  # create them, so they belong to whoever holds the credentials.
  def owns_upstream_item?(upstream_item)
    upstream_client_user_id = upstream_item[:clientUserId].to_s
    return upstream_client_user_id == client_user_id if upstream_client_user_id.present?

    upstream_item.dig(:connector, :id).to_i == MEU_PLUGGY_CONNECTOR_ID
  end

  # Whether Pluggy Connect can log in to this connection's bank again for the
  # same item: true for items the widget created. A Meu Pluggy item is renewed
  # in Meu Pluggy instead, and may come back under a new Item ID. Unknown
  # until the first import has read the item's connector.
  def reconnectable?
    connector_id = raw_institution_payload.is_a?(Hash) ? raw_institution_payload["id"] : nil
    connector_id.present? && connector_id.to_i != MEU_PLUGGY_CONNECTOR_ID
  end

  # Whether another active connection of the family already has this Item
  # ID: two would share the item, and deleting either deletes it at Pluggy
  # for both.
  def connected_elsewhere?(item_id = pluggy_item_id)
    item_id.present? && family.pluggy_items.active.where(pluggy_item_id: item_id).where.not(id: id).exists?
  end

  # Why this connection's Item ID cannot be used with its credentials, as an
  # error key under pluggy_items.errors, or nil when it can.
  def upstream_item_problem
    return :item_id_required if pluggy_item_id.blank?
    return :credentials_required unless credentials_configured?
    return :item_already_connected if connected_elsewhere?

    owns_upstream_item?(pluggy_provider.get_item) ? nil : :item_not_owned
  rescue ::Provider::Pluggy::AuthenticationError => e
    e.error_type == :client_secret_expired ? :client_secret_expired : :invalid_credentials
  rescue ::Provider::Pluggy::Error => e
    e.error_type == :not_found ? :item_not_found : :pluggy_unreachable
  rescue Timeout::Error, SocketError, SystemCallError, OpenSSL::SSL::SSLError
    :pluggy_unreachable
  end

  # How close a consent's end has to be, and how long the bank can go without
  # an update Pluggy reads, before the connection warns. Meu Pluggy refreshes
  # its banks about once a day.
  CONSENT_WARNING_WINDOW = 14.days
  UPSTREAM_STALE_AFTER = 3.days

  def consent_expiring_soon?(within: CONSENT_WARNING_WINDOW)
    consent_expires_at.present? && consent_expires_at.future? && consent_expires_at <= within.from_now
  end

  # A Meu Pluggy connection can stop refreshing its bank while Pluggy keeps
  # answering UPDATED with the data it read last; only its update time tells.
  def upstream_stale?
    upstream_updated_at.present? && upstream_updated_at < UPSTREAM_STALE_AFTER.ago
  end

  # Something the user should act on soon while the data still arrives, as
  # { code:, count: } (and date: for a consent), or nil. Unlike
  # requires_update, which takes precedence, it does not change the
  # connection's status or stop its accounts from being pruned.
  def connection_warning
    return if requires_update?

    if consent_expiring_soon?
      { code: :consent_expiring, date: consent_expires_at.to_date, count: [ ((consent_expires_at - Time.current) / 1.day).ceil, 1 ].max }
    elsif upstream_stale?
      { code: :upstream_stale, count: ((Time.current - upstream_updated_at) / 1.day).floor }
    end
  end

  # Why the bank login behind an upstream item (Provider::Pluggy.get_item
  # response) needs the user, or nil when Pluggy can keep updating it. Pluggy
  # still answers with the data it read last, so this is not a sync failure.
  def self.attention_reason(upstream_item)
    consent_expires_at = Time.zone.parse(upstream_item["consentExpiresAt"].to_s) if upstream_item["consentExpiresAt"].present?
    return :consent_expired if consent_expires_at&.past?
    return :login_error if upstream_item["status"] == "LOGIN_ERROR"
    return :waiting_user_input if upstream_item["status"] == "WAITING_USER_INPUT"

    :user_action_required if upstream_item["executionStatus"].in?(USER_ACTION_EXECUTION_STATUSES)
  rescue ArgumentError
    nil
  end

  # Pluggy failures that may pass: a later delete can still reach it.
  TRANSIENT_DELETE_ERROR_TYPES = %i[rate_limited fetch_failed].freeze

  # Deletes this connection's item at Pluggy, which wipes the stored bank
  # login and revokes its consent. Only an item the widget created: a Meu
  # Pluggy item belongs to the user's Meu Pluggy account and is left alone,
  # as is an item whose connector was never read. False when Pluggy could
  # not be reached, or answered busy or with a server error, so the delete
  # can be tried again; true otherwise, including when Pluggy refuses for
  # good (credentials it no longer accepts), which is logged.
  #
  # PluggyItemsController#destroy calls this before anything is removed and
  # keeps the connection on false. As a before_destroy callback, for a
  # connection deleted with its family, the answer is not waited for.
  def delete_upstream_item
    return true unless reconnectable? && credentials_configured? && pluggy_item_id.present?

    pluggy_provider.delete_item
    true
  rescue ::Provider::Pluggy::Error, Timeout::Error, SocketError, SystemCallError, OpenSSL::SSL::SSLError => e
    return true if e.is_a?(::Provider::Pluggy::Error) && e.error_type == :not_found

    transient = !e.is_a?(::Provider::Pluggy::Error) || e.error_type.in?(TRANSIENT_DELETE_ERROR_TYPES)
    Rails.logger.warn("PluggyItem #{id} - could not delete item at Pluggy: #{e.class} (#{e.try(:error_type)})")
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "warn",
      message: "Could not delete the Pluggy item of connection #{id}",
      source: self.class.name,
      provider_key: "pluggy",
      family: family,
      metadata: { pluggy_item_id: id, transient: transient, error_class: e.class.name, error_type: e.try(:error_type) }
    )
    !transient
  end

  def redirect_url
    ENV["PLUGGY_REDIRECT_URL"].presence || "sureapp://oauth/callback"
  end

  private
    def forget_connector
      raw_institution_payload_will_change!
      self.raw_institution_payload = nil
    end
end
