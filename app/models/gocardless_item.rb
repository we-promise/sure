# frozen_string_literal: true

class GocardlessItem < ProviderItem
  include Provided, Encryptable, DestroyableLater, ProviderDisconnectable

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  # Encrypt sensitive credentials if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :secret_id, deterministic: true
    encrypts :secret_key, deterministic: true
    # The bearer token can read every requisition under these credentials.
    encrypts :access_token
  end

  # A token minted for the old credentials must not outlive them.
  before_save :clear_access_token, if: -> { will_save_change_to_secret_id? || will_save_change_to_secret_key? }

  validates :name, presence: true
  validates :secret_id, presence: true, on: :create
  validates :secret_key, presence: true, on: :create

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :gocardless_accounts, dependent: :destroy
  has_many :accounts, through: :gocardless_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  # Required by Family::Syncer, which discovers provider items reflectively: any
  # `*_items` association whose model includes Syncable is expected to answer
  # `syncable`. Without it the nightly family sync raises NoMethodError for EVERY
  # provider, not just this one.
  scope :syncable, -> { active.consented }

  # Requisition statuses before the user finishes at the bank, or after a rejection.
  # Such an item holds no usable consent and must not sync or show on /accounts.
  UNCONSENTED_REQUISITION_STATUSES = %w[CR GC UA RJ SA GA].freeze
  scope :consented, -> {
    where.not(requisition_id: nil)
         .where("gocardless_items.requisition_status IS NULL OR gocardless_items.requisition_status NOT IN (?)", UNCONSENTED_REQUISITION_STATUSES)
  }

  scope :with_credentials, -> { where.not(secret_id: [ nil, *BLANK_TOKEN_SENTINELS ]).where.not(secret_key: [ nil, *BLANK_TOKEN_SENTINELS ]) }

  # Import data from provider API
  def import_latest_gocardless_data(sync_start_date: nil)
    provider = gocardless_provider
    unless provider
      Rails.logger.error "GocardlessItem #{id} - Cannot import: provider is not configured"
      raise StandardError, I18n.t("gocardless_items.errors.provider_not_configured")
    end

    GocardlessItem::Importer.new(self, gocardless_provider: provider).import
  rescue => e
    Rails.logger.error "GocardlessItem #{id} - Failed to import data: #{e.message}"
    raise
  end

  # Process linked accounts after data import
  def process_accounts
    return [] if gocardless_accounts.empty?

    results = []
    linked_gocardless_accounts.includes(account_provider: :account).each do |gocardless_account|
      begin
        result = GocardlessAccount::Processor.new(gocardless_account).process
        results << { gocardless_account_id: gocardless_account.id, success: true, result: result }
      rescue => e
        Rails.logger.error "GocardlessItem #{id} - Failed to process account #{gocardless_account.id}: #{e.message}"
        capture_debug("GoCardless account processing failed", error: e, gocardless_account: gocardless_account)
        results << { gocardless_account_id: gocardless_account.id, success: false, error: e.message }
      end
    end

    results
  end

  # Schedule sync jobs for all linked accounts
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
        Rails.logger.error "GocardlessItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
        results << { account_id: account.id, success: false, error: e.message }
      end
    end

    results
  end

  def upsert_gocardless_snapshot!(accounts_snapshot)
    assign_attributes(
      raw_payload: accounts_snapshot
    )

    save!
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  # Linked accounts (have AccountProvider association)
  def linked_gocardless_accounts
    gocardless_accounts.joins(:account_provider)
  end

  # Unlinked accounts (no AccountProvider association)
  def unlinked_gocardless_accounts
    gocardless_accounts.left_joins(:account_provider).where(account_providers: { id: nil })
  end

  def sync_status_summary
    total_accounts = total_accounts_count
    linked_count = linked_accounts_count
    unlinked_count = unlinked_accounts_count

    if total_accounts == 0
      I18n.t("gocardless_items.sync_status.no_accounts")
    elsif unlinked_count == 0
      I18n.t("gocardless_items.sync_status.synced", count: linked_count)
    else
      I18n.t("gocardless_items.sync_status.synced_with_setup", linked: linked_count, unlinked: unlinked_count)
    end
  end

  def linked_accounts_count
    gocardless_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    gocardless_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).count
  end

  def total_accounts_count
    gocardless_accounts.count
  end

  def institution_display_name
    institution_name.presence || name
  end

  def clear_access_token
    self.access_token = nil
    self.access_token_expires_at = nil
  end

  # Support-visible record of a failure (docs/llm-guides/providers.md). Never raises.
  def capture_debug(message, error: nil, gocardless_account: nil, level: "error", source: self.class.name, **metadata)
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: level,
      message: [ message, error&.message ].compact.join(": "),
      source: source,
      provider_key: "gocardless",
      family: family,
      account_provider: gocardless_account&.account_provider,
      metadata: {
        gocardless_item_id: id,
        gocardless_account_id: gocardless_account&.id,
        error_class: error&.class&.name,
        error_type: error.respond_to?(:error_type) ? error.error_type : nil,
        response: error.respond_to?(:response_data) ? error.response_data : nil
      }.merge(metadata).compact
    )
  end

  def connected_institutions
    gocardless_accounts.includes(:account)
                  .where.not(institution_metadata: nil)
                  .map { |acc| acc.institution_metadata }
                  .uniq { |inst| inst["name"] || inst["institution_name"] }
  end

  def institution_summary
    institutions = connected_institutions
    case institutions.count
    when 0
      I18n.t("gocardless_items.institution_summary.none")
    else
      I18n.t("gocardless_items.institution_summary.count", count: institutions.count)
    end
  end

  def credentials_configured?
    secret_id.present? && secret_key.present?
  end

  def consent_expiring_soon?(within: 14.days)
    consent_expires_at.present? && consent_expires_at <= within.from_now
  end

  # Expired (EX) or rejected requisitions never recover; only a new consent will.
  def needs_reconnect?
    requires_update? || consent_expiring_soon? || requisition_status.to_s.in?(%w[EX RJ])
  end
end
