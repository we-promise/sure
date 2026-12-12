# frozen_string_literal: true

require "digest"

class CoverflexItem < ProviderItem
  include Encryptable, DestroyableLater

  class SessionBusyError < Provider::Coverflex::Error; end

  SESSION_LOCK_SCOPE = "coverflex-session".freeze

  attr_accessor :password, :otp, :history_otp

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :email
    encrypts :session_blob, deterministic: true
  end

  belongs_to :family
  has_many :coverflex_accounts, dependent: :destroy
  has_many :accounts, through: :coverflex_accounts

  validates :name, :email, :session_blob, presence: true

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active.where(status: :good).with_credentials }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  scope :with_credentials, -> { where.not(session_blob: BLANK_TOKEN_SENTINELS) }

  def credentials_configured?
    session_blob.present?
  end

  def import_latest_coverflex_data(sync_start_date: nil)
    CoverflexItem::Importer.new(self, provider: -> { coverflex_provider }, sync_start_date: sync_start_date).import
  end

  def with_session_lock(wait: true)
    connection = self.class.lease_connection
    key = Digest::SHA256.hexdigest("#{SESSION_LOCK_SCOPE}:#{id}")[0, 16].to_i(16) & ((1 << 63) - 1)
    sql = wait ? "SELECT pg_advisory_lock(?)::text" : "SELECT pg_try_advisory_lock(?)"
    acquired = session_lock_query(connection, self.class.sanitize_sql_array([ sql, key ]))
    raise SessionBusyError, "Coverflex connection is busy" if !wait && !acquired

    begin
      @session_lock_connection = connection
      @session_lock_backend_pid = session_lock_backend_pid(connection)
      reload
      result = yield
      ensure_session_lock!
      result
    ensure
      begin
        release_session_lock(connection, key)
      ensure
        @session_lock_connection = nil
        @session_lock_backend_pid = nil
      end
    end
  end

  def update_session(**attributes)
    ensure_session_lock!
    update(**attributes)
  end

  def update_session!(**attributes)
    ensure_session_lock!
    update!(**attributes)
  end

  def ensure_session_lock!
    connection = self.class.lease_connection
    return if @session_lock_connection == connection &&
      @session_lock_backend_pid.present? &&
      session_lock_backend_pid(connection) == @session_lock_backend_pid

    raise Provider::Coverflex::TransientError, "Coverflex session lock was lost"
  end

  def history_verification_pending?
    coverflex_provider.history_verification_pending?
  end

  def history_authorized?
    coverflex_provider.history_authorized?
  end

  def request_history_authorization!
    failure = nil
    with_session_lock(wait: false) do
      with_lock do
        raise Provider::Coverflex::Error, "Wait for the Coverflex sync to finish before authorizing history" if syncing?

        provider = coverflex_provider
        next if provider.history_verification_pending?

        begin
          update_session!(session_blob: provider.refresh_session!)
          pocket_id = coverflex_accounts.first&.account_id
          raise Provider::Coverflex::Error, "Sync the Coverflex meal wallet before requesting history" if pocket_id.blank?

          provider.request_history_authorization!(pocket_id: pocket_id)
        rescue Provider::Coverflex::HistoryVerificationRequiredError
          # Persist the pending challenge without rolling back rotated session tokens.
        rescue Provider::Coverflex::Error => e
          failure = e
        ensure
          update_session!(session_blob: provider.session_blob)
        end
      end
    end
    raise failure if failure
  end

  def verify_history_otp!(code)
    failure = nil
    with_session_lock(wait: false) do
      raise Provider::Coverflex::Error, "Wait for the Coverflex sync to finish before authorizing history" if syncing?

      provider = coverflex_provider
      begin
        update_session!(session_blob: provider.refresh_session!)
        with_lock do
          raise Provider::Coverflex::Error, "Wait for the Coverflex sync to finish before authorizing history" if syncing?

          provider.verify_history_otp!(otp: code)
        end
      rescue Provider::Coverflex::Error => e
        failure = e
      ensure
        update_session!(session_blob: provider.session_blob)
      end
    end
    raise failure if failure
  end

  def process_accounts
    linked_coverflex_accounts.includes(account_provider: :account).filter_map do |coverflex_account|
      account = coverflex_account.current_account
      next if account.nil? || account.pending_deletion? || account.disabled?

      CoverflexAccount::Processor.new(coverflex_account).process
      { coverflex_account_id: coverflex_account.id, success: true }
    rescue => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to process Coverflex account",
        source: self.class.name,
        provider_key: "coverflex",
        family: family,
        account_provider: coverflex_account.account_provider,
        metadata: { coverflex_item_id: id, coverflex_account_id: coverflex_account.id, error_class: e.class.name }
      )
      { coverflex_account_id: coverflex_account.id, success: false, error: I18n.t("coverflex_items.syncer.account_processing_failed") }
    end
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    accounts.visible.each_with_object([]) do |account, results|
      account.sync_later(
        parent_sync: parent_sync,
        window_start_date: window_start_date,
        window_end_date: window_end_date
      )
      results << { account_id: account.id, success: true }
    rescue => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to schedule Coverflex account sync",
        source: self.class.name,
        provider_key: "coverflex",
        family: family,
        account: account,
        metadata: { coverflex_item_id: id, account_id: account.id, error_class: e.class.name }
      )
      results << { account_id: account.id, success: false, error: I18n.t("coverflex_items.syncer.account_sync_failed") }
    end
  end

  def linked_coverflex_accounts
    coverflex_accounts.joins(:account_provider)
  end

  def has_completed_initial_setup?
    linked_coverflex_accounts.exists?
  end

  def institution_display_name
    I18n.t("providers.coverflex.name")
  end

  # Every Coverflex wallet belongs to Coverflex itself.
  def connected_institutions
    [ { "name" => institution_display_name } ]
  end

  def institution_summary
    institution_display_name
  end

  def linked_accounts_count
    linked_coverflex_accounts.count
  end

  def setup_provider_accounts
    unlinked = coverflex_accounts.left_joins(:account_provider).where(account_providers: { id: nil })
    missing_ids = unlinked.select(&:missing_from_provider?).map(&:id)
    coverflex_accounts.where.not(id: missing_ids)
  end

  def unlinked_accounts_count
    setup_provider_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).count
  end

  def total_accounts_count
    setup_provider_accounts.count
  end

  def sync_status_summary
    return I18n.t("coverflex_items.sync_status.requires_update") if requires_update?

    if total_accounts_count.zero?
      I18n.t("coverflex_items.sync_status.no_accounts")
    elsif unlinked_accounts_count.zero?
      I18n.t("coverflex_items.sync_status.all_linked", count: linked_accounts_count)
    else
      I18n.t("coverflex_items.sync_status.partial", linked: linked_accounts_count, unlinked: unlinked_accounts_count)
    end
  end

  def reload(*)
    super.tap do
      @password = nil
      @otp = nil
      @history_otp = nil
    end
  end

  private

    def session_lock_backend_pid(connection)
      session_lock_query(connection, "SELECT pg_backend_pid()").to_i
    end

    def session_lock_query(connection, sql)
      connection.uncached { connection.select_value(sql) }
    end

    def release_session_lock(connection, key)
      released = false
      if @session_lock_backend_pid.present? && session_lock_backend_pid(connection) != @session_lock_backend_pid
        Rails.logger.warn("Coverflex session lock ended with its database session for item #{id}")
      else
        unlocked = session_lock_query(connection, self.class.sanitize_sql_array([ "SELECT pg_advisory_unlock(?)", key ]))
        raise Provider::Coverflex::TransientError, "Coverflex session lock could not be released" unless unlocked
      end
      released = true
    ensure
      connection.throw_away! unless released
    end

    def coverflex_provider
      Provider::Coverflex.new(session_blob: session_blob) { |updated_blob| update_session!(session_blob: updated_blob) }
    end
end
