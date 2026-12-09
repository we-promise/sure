# frozen_string_literal: true

class WebullItem < ProviderItem
  include Provided, Encryptable, DestroyableLater, ProviderDisconnectable

  # Disconnecting keeps imported data; there is no purge (see Financekit::Purge) yet.
  self.supports_discard = false

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :app_key, deterministic: true
    encrypts :app_secret, deterministic: true
    encrypts :access_token, deterministic: true
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  before_update :forget_access_token, if: -> { will_save_change_to_app_key? || will_save_change_to_app_secret? }

  validates :name, presence: true
  validates :app_key, presence: true, on: :create
  validates :app_secret, presence: true, on: :create

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :webull_accounts, dependent: :destroy
  has_many :accounts, through: :webull_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  # Family::Syncer calls this on every *_items association; without it the nightly sync breaks.
  scope :syncable, -> { active }
  scope :with_credentials, -> { where.not(app_key: [ nil, *BLANK_TOKEN_SENTINELS ]).where.not(app_secret: [ nil, *BLANK_TOKEN_SENTINELS ]) }

  def self.resolve_for(family:, webull_item_id: nil)
    normalized_id = webull_item_id.to_s.strip.presence
    return family.webull_items.active.with_credentials.find_by(id: normalized_id) if normalized_id.present?

    credentialed_items = family.webull_items.active.with_credentials.ordered
    credentialed_items.first if credentialed_items.one?
  end

  def import_latest_webull_data(sync_start_date: nil)
    provider = authorized_webull_provider!
    WebullItem::Importer.new(self, webull_provider: provider).import
  rescue => e
    Rails.logger.error "WebullItem #{id} - Failed to import data: #{e.message}"
    raise
  end

  def process_accounts
    return [] if webull_accounts.empty?

    results = []
    linked_webull_accounts.includes(account_provider: :account).each do |webull_account|
      begin
        result = WebullAccount::Processor.new(webull_account).process
        results << { webull_account_id: webull_account.id, success: true, result: result }
      rescue => e
        Rails.logger.error "WebullItem #{id} - Failed to process account #{webull_account.id}: #{e.message}"
        results << { webull_account_id: webull_account.id, success: false, error: e.message }
      end
    end

    results
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    return [] if accounts.empty?

    results = []
    accounts.visible.each do |account|
      begin
        account.sync_later(
          parent_sync: parent_sync,
          window_start_date: window_start_date,
          window_end_date: window_end_date
        )
        results << { account_id: account.id, success: true }
      rescue => e
        Rails.logger.error "WebullItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
        results << { account_id: account.id, success: false, error: e.message }
      end
    end

    results
  end

  def upsert_webull_snapshot!(accounts_snapshot)
    update!(raw_payload: accounts_snapshot)
  end

  def linked_webull_accounts
    webull_accounts.with_linked
  end

  def unlinked_webull_accounts
    webull_accounts.without_linked
  end

  def sync_status_summary
    total_accounts = total_accounts_count
    linked_count = linked_accounts_count
    unlinked_count = unlinked_accounts_count

    if total_accounts == 0
      I18n.t("webull_items.sync_status.no_accounts")
    elsif unlinked_count == 0
      I18n.t("webull_items.sync_status.synced", count: linked_count)
    else
      I18n.t("webull_items.sync_status.synced_with_setup", linked: linked_count, unlinked: unlinked_count)
    end
  end

  def linked_accounts_count
    linked_webull_accounts.count
  end

  def unlinked_accounts_count
    unlinked_webull_accounts.count
  end

  def total_accounts_count
    webull_accounts.count
  end

  def institution_display_name
    institution_name.presence || institution_domain.presence || name
  end

  def connected_institutions
    webull_accounts.includes(:account)
                  .where.not(institution_metadata: nil)
                  .map { |acc| acc.institution_metadata }
                  .uniq { |inst| inst["name"] || inst["institution_name"] }
  end

  def institution_summary
    count = connected_institutions.count
    count.zero? ? I18n.t("webull_items.institution_summary.none") : I18n.t("webull_items.institution_summary.count", count: count)
  end

  def credentials_configured?
    app_key.present? && app_secret.present?
  end
end
