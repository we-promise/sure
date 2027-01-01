# frozen_string_literal: true

class OpenBankingIoItem < ProviderItem
  include Provided, Encryptable, DestroyableLater

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :api_key
    encrypts :private_key
    encrypts :private_key_v3
    encrypts :key_user
  end

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later
  has_many :open_banking_io_accounts, dependent: :destroy
  has_many :accounts, through: :open_banking_io_accounts

  validates :name, :api_key, presence: true
  validates :private_key, presence: true, unless: :private_key_v3?
  # A private key opens all of the user's bank data.
  validate :private_keys_are_stored_encrypted

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active }
  scope :ordered, -> { order(created_at: :desc) }
  # Every connection has them: the API key and one of the private keys are required.
  scope :with_credentials, -> { all }

  def import_latest_open_banking_io_data
    Importer.new(self).import
  end

  def process_accounts
    visible_linked_accounts.map do |open_banking_io_account|
      success = OpenBankingIoAccount::Processor.new(open_banking_io_account).process
      { open_banking_io_account_id: open_banking_io_account.id, success: success }
    rescue => e
      capture_error("Failed to process account", e, open_banking_io_account: open_banking_io_account)
      { open_banking_io_account_id: open_banking_io_account.id, success: false }
    end
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    accounts.visible.map do |account|
      account.sync_later(parent_sync: parent_sync, window_start_date: window_start_date, window_end_date: window_end_date)
      { account_id: account.id, success: true }
    rescue => e
      capture_error("Failed to schedule account sync", e, account: account)
      { account_id: account.id, success: false }
    end
  end

  def visible_linked_accounts
    open_banking_io_accounts.joins(:account).merge(Account.visible)
  end

  # A sync that left something for the user to do says so first.
  def sync_status_summary
    notice = latest_sync_record&.sync_stats.to_h.dig("errors", 0, "message")
    return notice if notice

    linked = linked_accounts_count
    unlinked = unlinked_accounts_count

    if total_accounts_count.zero?
      I18n.t("open_banking_io_items.sync_status.no_accounts")
    elsif unlinked.zero?
      I18n.t("open_banking_io_items.sync_status.synced", count: linked)
    else
      I18n.t("open_banking_io_items.sync_status.synced_with_setup", linked: linked, unlinked: unlinked)
    end
  end

  def linked_accounts_count
    open_banking_io_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    open_banking_io_accounts.needs_setup.count
  end

  def total_accounts_count
    open_banking_io_accounts.count
  end

  def connected_institutions
    open_banking_io_accounts.pluck(:institution_metadata).compact.uniq
  end

  def institution_summary
    names = connected_institutions.filter_map { |institution| institution["name"] }
    return names.first if names.one?

    I18n.t("open_banking_io_items.institution_summary", count: names.size)
  end

  def credentials_update_required?
    requires_update?
  end

  def credentials_configured?
    api_key.present? && (private_key.present? || private_key_v3.present?)
  end

  def capture_error(message, error, open_banking_io_account: nil, account: open_banking_io_account&.account, **metadata)
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "error",
      message: message,
      source: self.class.name,
      provider_key: "open_banking_io",
      family: family,
      account: account,
      account_provider: open_banking_io_account&.account_provider,
      metadata: { open_banking_io_item_id: id, open_banking_io_account_id: open_banking_io_account&.id, error_class: error.class.name, error_message: error.message, **metadata }.compact
    )
  end

  private

    def private_keys_are_stored_encrypted
      return if self.class.encryption_ready? || !(will_save_change_to_private_key? || will_save_change_to_private_key_v3?)

      errors.add(:base, I18n.t("open_banking_io_items.errors.encryption_unavailable"))
    end
end
