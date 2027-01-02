class LunchflowItem < ProviderItem
  include Provided, Encryptable, DestroyableLater

  DEFAULT_BASE_URL = "https://lunchflow.app/api/v1".freeze

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  # Encrypt sensitive credentials and raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :api_key, deterministic: true
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  validates :name, presence: true
  validates :api_key, presence: true, on: :create
  validate :sync_start_date_must_be_valid

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :lunchflow_accounts, dependent: :destroy
  has_many :accounts, through: :lunchflow_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  scope :with_credentials, -> { where.not(api_key: [ nil, "" ]) }

  # The family's credentialed connection with this id, or its only one.
  def self.resolve_for(family:, lunchflow_item_id: nil)
    normalized_id = lunchflow_item_id.to_s.strip.presence
    return family.lunchflow_items.active.with_credentials.find_by(id: normalized_id) if normalized_id.present?

    credentialed_items = family.lunchflow_items.active.with_credentials.ordered
    credentialed_items.first if credentialed_items.one?
  end

  def import_latest_lunchflow_data(sync_start_date: nil)
    provider = lunchflow_provider
    unless provider
      Rails.logger.error "LunchflowItem #{id} - Cannot import: Lunchflow provider is not configured (missing API key)"
      raise StandardError.new("Lunchflow provider is not configured")
    end

    LunchflowItem::Importer.new(self, lunchflow_provider: provider, sync_start_date: sync_start_date).import
  rescue => e
    Rails.logger.error "LunchflowItem #{id} - Failed to import data: #{e.message}"
    raise
  end

  def process_accounts
    return [] if lunchflow_accounts.empty?

    results = []
    # Only process accounts that are linked and have active status
    lunchflow_accounts.joins(:account).merge(Account.visible).each do |lunchflow_account|
      begin
        result = LunchflowAccount::Processor.new(lunchflow_account, balance_reading: balance_readings[lunchflow_account.id]).process
        results << { lunchflow_account_id: lunchflow_account.id, success: true, result: result }
      rescue => e
        Rails.logger.error "LunchflowItem #{id} - Failed to process account #{lunchflow_account.id}: #{e.message}"
        results << { lunchflow_account_id: lunchflow_account.id, success: false, error: e.message }
        # Continue processing other accounts even if one fails
      end
    end

    results
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    return [] if accounts.empty?

    results = []
    # Only schedule syncs for active accounts
    accounts.visible.each do |account|
      begin
        account.sync_later(
          parent_sync: parent_sync,
          window_start_date: window_start_date,
          window_end_date: window_end_date
        )
        results << { account_id: account.id, success: true }
      rescue => e
        Rails.logger.error "LunchflowItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
        results << { account_id: account.id, success: false, error: e.message }
        # Continue scheduling other accounts even if one fails
      end
    end

    results
  end

  def upsert_lunchflow_snapshot!(accounts_snapshot)
    assign_attributes(
      raw_payload: accounts_snapshot
    )

    save!
  end

  def has_completed_initial_setup?
    # Setup is complete if we have any linked accounts
    accounts.any?
  end

  def sync_status_summary
    # Use centralized count helper methods for consistency
    total_accounts = total_accounts_count
    linked_count = linked_accounts_count
    unlinked_count = unlinked_accounts_count

    if total_accounts == 0
      I18n.t("lunchflow_items.lunchflow_item.sync_status.no_accounts")
    elsif unlinked_count == 0
      I18n.t("lunchflow_items.lunchflow_item.sync_status.synced", count: linked_count)
    else
      I18n.t(
        "lunchflow_items.lunchflow_item.sync_status.partial_setup",
        count: unlinked_count,
        linked: linked_count,
        unlinked: unlinked_count
      )
    end
  end

  def linked_accounts_count
    lunchflow_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    lunchflow_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).count
  end

  def total_accounts_count
    lunchflow_accounts.count
  end

  def institution_display_name
    # Try to get institution name from stored metadata
    institution_name.presence || institution_domain.presence || name
  end

  def connected_institutions
    # Get unique institutions from all accounts
    lunchflow_accounts.includes(:account)
                      .where.not(institution_metadata: nil)
                      .map { |acc| acc.institution_metadata }
                      .uniq { |inst| inst["name"] || inst["institution_name"] }
  end

  def institution_summary
    institutions = connected_institutions
    case institutions.count
    when 0
      "No institutions connected"
    when 1
      institutions.first["name"] || institutions.first["institution_name"] || "1 institution"
    else
      "#{institutions.count} institutions"
    end
  end

  def credentials_configured?
    api_key.present?
  end

  def effective_base_url
    return DEFAULT_BASE_URL if base_url.blank?

    uri = URI.parse(base_url)
    return DEFAULT_BASE_URL unless uri.is_a?(URI::HTTPS)
    return DEFAULT_BASE_URL unless uri.host == "lunchflow.app"
    return DEFAULT_BASE_URL unless [ "", "/", "/api/v1", "/api/v1/" ].include?(uri.path)
    return DEFAULT_BASE_URL unless uri.query.blank?
    return DEFAULT_BASE_URL unless uri.fragment.blank?

    DEFAULT_BASE_URL
  rescue URI::InvalidURIError
    DEFAULT_BASE_URL
  end

  private

    def sync_start_date_must_be_valid
      if sync_start_date.nil?
        # A value that isn't a date casts to nil; reject it instead of clearing the saved date.
        errors.add(:sync_start_date, :invalid) if sync_start_date_before_type_cast.present?
      elsif sync_start_date.to_date > Date.current
        errors.add(:sync_start_date, :invalid)
      end
    end
end
