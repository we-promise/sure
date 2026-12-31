# frozen_string_literal: true

class BybitItem < ProviderItem
  include Provided, Encryptable, DestroyableLater

  REGIONS = Provider::Bybit::HOSTS.keys.freeze
  PEM_PATTERN = /\A-----BEGIN ([A-Z ]*PRIVATE KEY)-----(.*)-----END \1-----\z/m

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :api_key, deterministic: true
    encrypts :api_secret
    encrypts :raw_payload
  end

  validates :name, presence: true
  validates :api_key, presence: true
  validates :api_secret, presence: true
  validates :region, inclusion: { in: REGIONS }

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :bybit_accounts, dependent: :destroy
  has_many :accounts, through: :bybit_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  scope :credentials_configured, -> { where.not(api_key: [ nil, "" ]).where.not(api_secret: [ nil, "" ]) }

  before_validation :strip_credentials

  def import_latest_bybit_data(sync_start_date: nil)
    provider = bybit_provider
    raise StandardError, I18n.t("bybit_items.syncer.credentials_invalid") unless provider

    BybitItem::Importer.new(self, bybit_provider: provider).import
  end

  def process_accounts
    linked_accounts = bybit_accounts.joins(:account).merge(Account.visible)

    linked_accounts.map do |bybit_account|
      BybitAccount::Processor.new(bybit_account).process
      { bybit_account_id: bybit_account.id, success: true }
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to process Bybit account: #{e.message}",
        source: self.class.name,
        provider_key: "bybit",
        family: family,
        account_provider: bybit_account.account_provider,
        metadata: { bybit_account_id: bybit_account.id, error_class: e.class.name }
      )
      { bybit_account_id: bybit_account.id, success: false, error: e.message }
    end
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    accounts.visible.map do |account|
      account.sync_later(parent_sync: parent_sync, window_start_date: window_start_date, window_end_date: window_end_date)
      { account_id: account.id, success: true }
    rescue StandardError => e
      Rails.logger.error "BybitItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
      { account_id: account.id, success: false, error: e.message }
    end
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  def sync_status_summary
    total = bybit_accounts.count
    unlinked = unlinked_accounts_count

    if total.zero?
      I18n.t("bybit_items.bybit_item.sync_status.no_accounts")
    elsif unlinked.zero?
      I18n.t("bybit_items.bybit_item.sync_status.all_synced", count: total)
    else
      I18n.t("bybit_items.bybit_item.sync_status.partial_sync", linked_count: total - unlinked, unlinked_count: unlinked)
    end
  end

  def unlinked_accounts
    bybit_accounts.left_joins(:account_provider).where(account_providers: { id: nil })
  end

  def unlinked_accounts_count
    unlinked_accounts.count
  end

  def institution_display_name
    institution_name.presence || name
  end

  def credentials_configured?
    api_key.to_s.strip.present? && api_secret.to_s.strip.present?
  end

  def stale_rate_accounts
    bybit_accounts
      .joins(:account)
      .where(accounts: { status: "active" })
      .where("bybit_accounts.extra -> 'bybit' ->> 'stale_rate' = 'true'")
  end

  def credentials_update_required?
    requires_update?
  end

  def set_bybit_institution_defaults!
    domain = region == "eu" ? "bybit.eu" : "bybit.com"

    update!(
      institution_name: "Bybit",
      institution_domain: domain,
      institution_url: "https://www.#{domain}",
      institution_color: "#F7A600"
    )
  end

  private

    def strip_credentials
      self.api_key = api_key.to_s.strip if api_key_changed? && !api_key.nil?
      self.api_secret = normalize_secret(api_secret) if api_secret_changed? && !api_secret.nil?
    end

    # A self-generated key's secret is an RSA private key in PEM. A password
    # field drops its line breaks, so the key is rebuilt from its armour and
    # base64 body, 64 characters a line.
    def normalize_secret(secret)
      value = secret.to_s.strip
      match = PEM_PATTERN.match(value)
      return value unless match

      body = match[2].gsub(/\s+/, "").scan(/.{1,64}/).join("\n")
      "-----BEGIN #{match[1]}-----\n#{body}\n-----END #{match[1]}-----"
    end
end
