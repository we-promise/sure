# frozen_string_literal: true

class BunqItem < ProviderItem
  # ProviderDisconnectable refuses a `discard` disposition this connection cannot
  # honour instead of silently retaining the data it was asked to remove; unlinking
  # itself is the kit's, through ProviderItem.
  include Provided, Encryptable, DestroyableLater, ProviderDisconnectable

  # Set to true once this provider implements removal of the data it imported, so
  # a client may disconnect with disposition "discard". Left false until then:
  # the capability is advertised to API clients, and claiming it without the
  # implementation would tell a family their data was deleted when it was not.
  # See Unlinking#unlink_all! and Financekit::Purge for the worked example.
  self.supports_discard = false

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  # Encrypt sensitive credentials and raw provider payloads if ActiveRecord
  # encryption is configured
  if encryption_ready?
    encrypts :api_key, deterministic: true
    # The bunq API context: the RSA private key signs the session request and the
    # two tokens are bearer credentials, so all three are encrypted at rest.
    encrypts :private_key
    encrypts :installation_token
    encrypts :session_token
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  validates :name, presence: true
  validates :api_key, presence: true, on: :create
  # The API key travels in the request body of the installation and device setup,
  # so a plaintext endpoint would hand it to anyone on the path. Blank means the
  # production endpoint; the sandbox and production choices are https already.
  validate :api_base_url_is_https

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :bunq_accounts, dependent: :destroy
  has_many :accounts, through: :bunq_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  scope :with_credentials, -> { where.not(api_key: [ nil, "" ]) }
  # bunq binds an installation token to the API key that created it, so a rotated key
  # cannot reuse the old installation: device-server keeps answering 400 "Incorrect API
  # key or IP address". Dropping the context makes the next sync handshake from scratch
  # with the new key (and therefore the IP it is used from).
  before_update :reset_bunq_api_context, if: :will_save_change_to_api_key?
  # Family::Syncer discovers provider items reflectively and calls `syncable` on every
  # `*_items` association whose model includes Syncable. Omitting this scope breaks the
  # whole nightly family sync, not just this provider.
  scope :syncable, -> { active }

  def syncer
    BunqItem::Syncer.new(self)
  end


  # Import data from provider API
  def import_latest_bunq_data(sync: nil)
    provider = bunq_provider
    unless provider
      Rails.logger.error "BunqItem #{id} - Cannot import: provider is not configured"
      raise StandardError, I18n.t("bunq_items.errors.provider_not_configured")
    end

    BunqItem::Importer.new(self, bunq_provider: provider, sync: sync).import
  rescue => e
    Rails.logger.error "BunqItem #{id} - Failed to import data: #{e.message}"
    raise
  end

  # Process linked accounts after data import
  def process_accounts
    return [] if bunq_accounts.empty?

    results = []
    linked_bunq_accounts.includes(account_provider: :account).each do |bunq_account|
      begin
        result = BunqAccount::Processor.new(bunq_account).process
        # An account whose payments partly failed is not a success: the ledger is
        # missing rows, and the sync's health should say so.
        success = result.nil? || result.fetch(:success, true)
        results << { bunq_account_id: bunq_account.id, success: success, result: result }
      rescue => e
        Rails.logger.error "BunqItem #{id} - Failed to process account #{bunq_account.id}: #{e.message}"
        results << { bunq_account_id: bunq_account.id, success: false, error: e.message }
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
        Rails.logger.error "BunqItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
        results << { account_id: account.id, success: false, error: e.message }
      end
    end

    results
  end

  def upsert_bunq_snapshot!(accounts_snapshot)
    assign_attributes(
      raw_payload: accounts_snapshot
    )

    save!
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  # Linked accounts (have AccountProvider association)
  def linked_bunq_accounts
    bunq_accounts.joins(:account_provider)
  end

  # Accounts the family could still turn into a Sure account: unlinked and
  # ACTIVE, so a cancelled or pending-acceptance account is never offered.
  def unlinked_bunq_accounts
    bunq_accounts.without_linked.linkable
  end

  def sync_status_summary
    total_accounts = total_accounts_count
    linked_count = linked_accounts_count
    unlinked_count = unlinked_accounts_count

    if total_accounts == 0
      I18n.t("bunq_items.sync_status.no_accounts")
    elsif unlinked_count == 0
      I18n.t("bunq_items.sync_status.synced", count: linked_count)
    else
      I18n.t("bunq_items.sync_status.synced_with_setup", linked: linked_count, unlinked: unlinked_count)
    end
  end

  def linked_accounts_count
    bunq_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    unlinked_bunq_accounts.count
  end

  def total_accounts_count
    bunq_accounts.count
  end

  def institution_display_name
    institution_name.presence || institution_domain.presence || name
  end

  def connected_institutions
    bunq_accounts.includes(:account)
                  .where.not(institution_metadata: nil)
                  .map { |acc| acc.institution_metadata }
                  .uniq { |inst| inst["name"] || inst["institution_name"] }
  end

  def institution_summary
    institutions = connected_institutions
    case institutions.count
    when 0
      I18n.t("bunq_items.institution_summary.none")
    else
      I18n.t("bunq_items.institution_summary.count", count: institutions.count)
    end
  end

  def credentials_configured?
    api_key.present?
  end

  # The setup form offers the endpoint as a Production/Sandbox choice, so this column
  # is expected to hold either nothing (production, which Provider::Bunq resolves as
  # the default) or the sandbox URL. A row written while any https endpoint was
  # accepted can still hold another one; it is reported as its own choice so saving
  # the form does not silently repoint the connection at production.
  def api_base_url_choice
    return :production if api_base_url.blank?
    return :sandbox if api_base_url.delete_suffix("/") == Provider::Bunq::SANDBOX_BASE_URL

    :custom
  end

  private

    # The API key travels in the request body of the installation and device setup,
    # so the host this row names receives a family's key: it may only ever be bunq's
    # own production endpoint (stored blank) or its sandbox.
    def api_base_url_is_https
      return if api_base_url.blank?

      uri = URI.parse(api_base_url)
      unless uri.is_a?(URI::HTTPS) && uri.host.present?
        errors.add(:api_base_url, "must be an https URL")
        return
      end

      return if api_base_url.delete_suffix("/") == Provider::Bunq::SANDBOX_BASE_URL

      errors.add(:api_base_url, "must be the bunq production or sandbox endpoint")
    rescue URI::InvalidURIError
      errors.add(:api_base_url, "must be an https URL")
    end

    def reset_bunq_api_context
      self.private_key = nil
      self.installation_token = nil
      self.installation_id = nil
      self.device_server_id = nil
      self.session_token = nil
      self.bunq_user_id = nil
    end
end
