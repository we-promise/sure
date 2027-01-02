# frozen_string_literal: true

class OpenfeedItem < ProviderItem
  include Provided, Encryptable, DestroyableLater

  TOKEN_REFRESH_BUFFER = 60.seconds
  DEFAULT_TIME_ZONE = "Australia/Sydney"
  DEFAULT_INITIAL_HISTORY_DAYS = 90

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :app_private_key
    encrypts :dpop_private_key
    encrypts :refresh_token
    encrypts :access_token
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  normalizes :app_id, :client_id, with: ->(id) { id.strip }

  before_validation :generate_keys, on: :create
  # Locked until the deletion commits, so a sync cannot swap the refresh token before it is revoked
  before_destroy -> { @latest = self.class.lock.find_by(id: id) }
  after_destroy_commit :revoke_refresh_token

  validates :name, presence: true

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :openfeed_accounts, dependent: :destroy
  has_many :accounts, through: :openfeed_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active.with_credentials }
  scope :ordered, -> { order(created_at: :desc) }
  scope :with_credentials, -> { where.not(refresh_token: nil).where.not(grant_id: nil) }

  def registered?
    app_id.present? && client_id.present?
  end

  def connected?
    refresh_token.present? && grant_id.present?
  end

  def credentials_configured?
    connected?
  end

  # A sign-in given up before any accounts were shared has a token but no grant
  def credentials_update_required?
    requires_update? || (refresh_token.present? && !connected?)
  end

  def public_jwks
    JSON.pretty_generate(Provider::Openfeed::Keys.jwks(app_private_key))
  end

  # The zone this connection's data is dated in. openfeed covers only Australian
  # banks, so a family without a usable zone gets an Australian one rather than UTC.
  def time_zone
    ActiveSupport::TimeZone[family.timezone.to_s] || ActiveSupport::TimeZone[DEFAULT_TIME_ZONE]
  end

  def local_date(time = Time.current)
    time.in_time_zone(time_zone).to_date
  end

  def default_sync_start_date(time = Time.current)
    local_date(time) - DEFAULT_INITIAL_HISTORY_DAYS.days
  end

  def store_tokens!(tokens)
    update!(
      access_token: tokens.access_token,
      access_token_expires_at: tokens.expires_in.seconds.from_now,
      refresh_token: tokens.refresh_token,
      grant_id: tokens.grant_id || grant_id,
      status: :good
    )
  end

  # Newer tokens, stored while a request still used the old one, are left as they are
  def mark_sign_in_ended!
    used_token = access_token
    with_lock { update!(status: :requires_update) if access_token == used_token }
  end

  # Discovery and the waits between attempts stay outside the row lock, so an outage
  # at openfeed does not block other work on the connection
  def fresh_access_token(rejected: nil)
    reload if access_token_stale?(rejected) # another process may have refreshed it
    return access_token unless access_token_stale?(rejected)

    auth = openfeed_auth
    auth.discovery
    Provider::Openfeed::Connection.with_retries { refresh_access_token_if_stale(auth, rejected) }
    access_token
  end

  # A running sync may have listed the accounts before the bank access changed, and
  # `sync_later` alone would join it, so that sync is asked to run another after it.
  def sync_later_after_sign_in
    running = syncs.visible.where(status: "syncing").first
    sync_later unless running&.request_full_resync_while_running
  end

  # `fetched_at` is the sync's start, so importing and processing agree on the day
  def import_latest_openfeed_data(sync: nil, fetched_at: Time.current)
    # A sign-in can store new tokens after the job loads this item but before the sync is marked running
    reload
    provider = openfeed_provider
    raise StandardError, I18n.t("openfeed_items.errors.provider_not_configured") unless provider

    OpenfeedItem::Importer.new(self, openfeed_provider: provider, sync: sync, fetched_at: fetched_at).import
  rescue => e
    capture_failure("openfeed import failed", e)
    raise
  end

  def process_accounts(as_of: local_date)
    linked_openfeed_accounts.includes(account_provider: :account).map do |openfeed_account|
      result = OpenfeedAccount::Processor.new(openfeed_account, as_of: as_of).process
      { openfeed_account_id: openfeed_account.id, success: result[:success], result: result }
    rescue => e
      capture_failure("Failed to process openfeed account", e, openfeed_account: openfeed_account)
      { openfeed_account_id: openfeed_account.id, success: false, error: e.message }
    end
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    accounts.visible.map do |account|
      account.sync_later(
        parent_sync: parent_sync,
        window_start_date: window_start_date,
        window_end_date: window_end_date
      )
      { account_id: account.id, success: true }
    rescue => e
      capture_failure("openfeed account sync scheduling failed", e, account_id: account.id)
      { account_id: account.id, success: false, error: e.message }
    end
  end

  def capture_debug_log(message, level:, source:, openfeed_account: nil, **metadata)
    DebugLogEntry.capture(
      category: "provider_sync",
      level: level,
      message: message,
      source: source,
      provider_key: provider_key,
      family: family,
      account_provider: openfeed_account&.account_provider,
      metadata: { openfeed_item_id: id, openfeed_account_id: openfeed_account&.id, **metadata }.compact
    )
  end

  def linked_openfeed_accounts
    openfeed_accounts.joins(:account).merge(Account.visible)
  end

  def sync_status_summary
    if account_counts[:total] == 0
      I18n.t("openfeed_items.sync_status.no_accounts")
    elsif account_counts[:needs_setup] == 0
      I18n.t("openfeed_items.sync_status.synced", count: account_counts[:linked])
    else
      I18n.t("openfeed_items.sync_status.synced_with_setup", linked: account_counts[:linked], unlinked: account_counts[:needs_setup])
    end
  end

  def connected_institutions
    openfeed_accounts.where.not(institution_metadata: nil).pluck(:institution_metadata).uniq
  end

  def institution_summary
    institutions = connected_institutions
    return I18n.t("openfeed_items.institution_summary.none") if institutions.empty?

    I18n.t("openfeed_items.institution_summary.count", count: institutions.count)
  end

  def linked_accounts_count
    account_counts[:linked]
  end

  def unlinked_accounts_count
    account_counts[:needs_setup]
  end

  def total_accounts_count
    account_counts[:total]
  end

  private

    def generate_keys
      self.app_private_key = Provider::Openfeed::Keys.generate if app_private_key.blank?
      self.dpop_private_key = Provider::Openfeed::Keys.generate if dpop_private_key.blank?
    end

    def revoke_refresh_token
      @latest.openfeed_auth.revoke(@latest.refresh_token) if @latest.refresh_token.present?
    rescue => e
      capture_failure("Failed to revoke the openfeed sign-in", e)
    end

    # The lock reloads the row, so a refresh token another process has already spent is never sent again
    def refresh_access_token_if_stale(auth, rejected)
      refusal = nil

      with_lock do
        store_tokens!(auth.refresh(refresh_token)) if access_token_stale?(rejected)
      rescue Provider::Openfeed::AuthenticationError => e
        # Raised after the transaction, which would otherwise roll the status back
        refusal = e
        update!(status: :requires_update)
      end

      raise refusal if refusal
    end

    def access_token_stale?(rejected)
      access_token.blank? ||
        access_token_expires_at.nil? ||
        access_token_expires_at <= TOKEN_REFRESH_BUFFER.from_now ||
        access_token == rejected
    end

    def capture_failure(message, error, **options)
      capture_debug_log(message, level: "error", source: self.class.name,
                        error_class: error.class.name, error: error.message, **options)
    end

    # One grouped query, because the accounts page shows all three counts for every connection
    def account_counts
      @account_counts ||= begin
        rows = openfeed_accounts
          .left_joins(:account_provider)
          .group(:ignored, Arel.sql("account_providers.id IS NULL"))
          .count

        {
          total: rows.values.sum,
          linked: rows.sum { |(_ignored, unlinked), count| unlinked ? 0 : count },
          needs_setup: rows.sum { |(ignored, unlinked), count| unlinked && !ignored ? count : 0 }
        }
      end
    end
end
