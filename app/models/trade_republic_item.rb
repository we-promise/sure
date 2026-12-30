class TradeRepublicItem < ApplicationRecord
  include Syncable, Provided, Unlinking, Encryptable, DestroyableLater

  # The PIN is accepted only for the authentication request. It is never
  # persisted; session restoration uses the encrypted session blob instead.
  attr_accessor :pin

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :phone_number, deterministic: true
    encrypts :session_blob
    encrypts :pending_login_state
  end

  belongs_to :family
  has_many :trade_republic_accounts, dependent: :destroy
  # A joint account is a connection of its own that acts for another customer
  # (subject_id) of the login behind session_source and takes over that
  # connection's session whenever it changes.
  belongs_to :session_source, class_name: "TradeRepublicItem", optional: true, inverse_of: :subject_items
  has_many :subject_items, class_name: "TradeRepublicItem", foreign_key: :session_source_id,
           inverse_of: :session_source, dependent: :destroy

  # QR login does not require the phone number or PIN. The account is created
  # in requires_update state first and receives its authenticated session after
  # the QR challenge is approved in the Trade Republic app.
  validates :phone_number, presence: true, unless: -> { requires_update? || session_configured? }

  scope :active, -> { where(scheduled_for_deletion: false) }
  # Matches ready_for_sync?: a session without a known end (stored before
  # session_expires_at existed) stays syncable until its next save sets one.
  scope :syncable, -> {
    active.where(status: :good, pending_login_state: nil).where.not(session_blob: [ nil, "" ])
      .where("trade_republic_items.session_expires_at IS NULL OR trade_republic_items.session_expires_at > ?", Time.current)
  }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }

  before_save :set_session_expires_at, if: -> { session_blob_changed? || (session_expires_at.nil? && session_configured?) }
  after_commit :share_session_with_subject_items, if: -> { saved_change_to_session_blob? && subject_id.blank? }
  after_commit :schedule_sync_before_session_expires, if: -> { saved_change_to_session_expires_at? && session_expires_at.present? }

  # Reloading represents a new persisted state; never carry an authentication
  # PIN across that boundary in the in-memory model instance.
  def reload(*)
    super.tap { @pin = nil }
  end

  def joint_account?
    subject_id.present?
  end

  # Offered even with a joint account connected: only Trade Republic knows
  # whether another one is missing, for example after it was disconnected.
  def joint_account_connectable?
    !joint_account? && ready_for_sync?
  end

  # A login on this connection also renews the session of its joint accounts.
  # A sync still running on the old session gets a follow-up.
  def sync_after_login
    [ self, *subject_items.active ].each do |item|
      running = item.syncs.visible.where(status: "syncing").first
      item.sync_later unless running&.request_full_resync_while_running
    end
  end

  # A new login, or the main connection, can replace the session while a sync
  # is running. What was learned from the old one must leave the new one alone.
  def require_login!(failed_session:)
    restore_attributes
    with_lock do
      update!(status: :requires_update) if session_blob == failed_session
    end
  end

  # Saves a sync's results. The session it returns only replaces the one the
  # sync started with.
  def store_sync_result!(attributes, started_with:, renewed_session:)
    transaction do
      stored = self.class.lock.find(id)
      if stored.session_blob == started_with
        attributes = attributes.merge(status: :good, session_blob: renewed_session.presence || started_with)
      end
      stored.update!(attributes)
    end
    reload
  end

  # A joint account is another customer of the same login, so it cannot show
  # up among this connection's accounts. It gets a connection of its own that
  # reuses this session.
  def connect_joint_accounts!
    looked_up_with = session_blob
    # Only a new login moves the expiry, so it tells logins apart. It is read
    # from the session, as the column stays empty on older rows until a save.
    login_ends_at = Provider::TradeRepublicSession.expires_at(looked_up_with)
    subject_ids = begin
      trade_republic_provider.joint_subject_ids(session_txt: looked_up_with)
    rescue Provider::TradeRepublicClient::AuthenticationRequired
      require_login!(failed_session: looked_up_with)
      raise
    end

    # The lock keeps a parallel lookup from connecting the same account twice.
    items = family.with_lock do
      # The connection may have changed during the lookup. A refreshed session
      # is passed on, but another login may belong to someone else.
      source = self.class.lock.find(id)
      next [] if source.scheduled_for_deletion?

      unless source.ready_for_sync? && Provider::TradeRepublicSession.expires_at(source.session_blob) == login_ends_at
        raise Provider::TradeRepublicClient::AuthenticationRequired, "Trade Republic login changed during the joint account lookup"
      end

      connected = family.trade_republic_items.active.where.not(subject_id: nil).pluck(:subject_id)

      (subject_ids.uniq - connected).map do |subject_id|
        subject_items.create!(
          family: family,
          name: I18n.t("trade_republic_items.connect_joint_account.item_name", locale: family.locale),
          status: :good,
          currency: currency,
          subject_id: subject_id,
          session_blob: source.session_blob
        )
      end
    end

    items.each(&:sync_later)
  end

  # Runs only until the first successful sync, so the setup dialog offers the
  # joint account together with the others and a removed one stays removed. A
  # failure must not fail the sync.
  def discover_joint_accounts
    return if joint_account? || has_completed_initial_setup? || subject_items.exists? || syncs.completed.exists?

    connect_joint_accounts!
  rescue => e
    DebugLogEntry.capture(
      category: "sync",
      level: "warn",
      message: "Trade Republic joint account lookup failed: #{e.class} - #{e.message}",
      source: "trade_republic",
      family: family,
      provider_key: "trade_republic",
      metadata: { trade_republic_item_id: id }
    )
  end

  def credentials_configured?
    phone_number.present? || session_configured?
  end

  def session_configured?
    session_blob.present?
  end

  def session_expired?
    session_configured? && session_expires_at.present? && session_expires_at <= Time.current
  end

  def needs_login?
    requires_update? || session_expired?
  end

  def ready_for_sync?
    good? && pending_login_state.blank? && session_configured? && !session_expired?
  end

  def import_latest_data
    provider = trade_republic_provider
    raise Provider::TradeRepublicClient::ConfigurationError, "Trade Republic connection is not configured" unless provider

    TradeRepublicItem::Importer.new(self, provider: provider).import
  rescue => e
    DebugLogEntry.capture(
      category: "sync",
      level: "error",
      message: "TradeRepublicItem #{id} - Failed to import data: #{e.message}",
      source: "trade_republic",
      family: family,
      provider_key: "trade_republic"
    )
    raise
  end

  def process_accounts
    return [] if trade_republic_accounts.empty?

    # Portfolio and Crypto before cash so Saveback trades exist before cash
    # reconciliation removes legacy Saveback withdrawals in the same
    # process_accounts pass, and cash settlements find the trade they link to.
    # The accounts are processed without a spanning transaction: each pass
    # derives its entries and reconciliations from the stored snapshots, so
    # when one account fails, the next successful sync repairs any trade or
    # settlement counterpart left halfway through a move.
    linked_trade_republic_accounts
      .includes(account_provider: :account)
      .order(Arel.sql("CASE kind WHEN 'portfolio' THEN 0 WHEN 'crypto' THEN 1 WHEN 'pea' THEN 2 WHEN 'cash' THEN 3 ELSE 4 END"), :id)
      .each_with_object([]) do |tr_account, results|
      account = tr_account.current_account
      next unless account
      next if account.pending_deletion? || account.disabled?

      begin
        result = TradeRepublicAccount::Processor.new(tr_account).process
        results << { trade_republic_account_id: tr_account.id, success: true, result: result }
      rescue => e
        DebugLogEntry.capture(
          category: "sync",
          level: "error",
          message: "TradeRepublicItem #{id} - Failed to process account #{tr_account.id}: #{e.message}",
          source: "trade_republic",
          family: family,
          provider_key: "trade_republic",
          account_provider_id: tr_account.account_provider&.id
        )
        results << { trade_republic_account_id: tr_account.id, success: false, error: e.message }
      end
    end
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    accounts.reject { |account| account.pending_deletion? || account.disabled? }.each_with_object([]) do |account, results|
      begin
        account.sync_later(
          parent_sync: parent_sync,
          window_start_date: window_start_date,
          window_end_date: window_end_date
        )
        results << { account_id: account.id, success: true }
      rescue => e
        DebugLogEntry.capture(
          category: "sync",
          level: "error",
          message: "TradeRepublicItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}",
          source: "trade_republic",
          family: family,
          provider_key: "trade_republic",
          account_id: account.id
        )
        results << { account_id: account.id, success: false, error: e.message }
      end
    end
  end

  def accounts
    trade_republic_accounts.includes(account_provider: :account).filter_map(&:current_account).uniq
  end

  def linked_trade_republic_accounts
    trade_republic_accounts.joins(:account_provider)
  end

  def linked_accounts_count
    trade_republic_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    trade_republic_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).count
  end

  def total_accounts_count
    trade_republic_accounts.count
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  def sync_status_summary
    total = total_accounts_count
    linked = linked_accounts_count
    unlinked = unlinked_accounts_count

    if total.zero?
      I18n.t("trade_republic_items.sync_status.no_accounts")
    elsif unlinked.zero?
      I18n.t("trade_republic_items.sync_status.all_linked", count: linked)
    else
      I18n.t("trade_republic_items.sync_status.partial", linked: linked, unlinked: unlinked)
    end
  end

  def institution_display_name
    I18n.t("trade_republic_items.defaults.name")
  end

  def sync_history(limit: 5)
    syncs.ordered.limit(limit)
  end

  def data_quality_summary
    positions = trade_republic_accounts.where(kind: %w[portfolio pea]).flat_map { |account| Array(account.raw_positions_payload) }
    portfolio_events = trade_republic_accounts.where(kind: %w[portfolio pea]).flat_map { |account| Array(account.raw_timeline_payload) }
    cash_events = trade_republic_accounts.where(kind: "cash").flat_map { |account| Array(account.raw_timeline_payload) }
    unique_events = TradeRepublicAccount::DataHelpers.unique_timeline_events(portfolio_events, cash_events)
    hash_positions = positions.select { |position| position.is_a?(Hash) }
    unknown_events = unique_events.count do |event|
      Provider::TradeRepublicTimelineEvent.classify(event) == :unknown
    end
    pending_trade_details = unique_events.count do |event|
      Provider::TradeRepublicClient.incomplete_trade_detail_event?(event)
    end

    {
      positions: hash_positions.size,
      unpriced_positions: hash_positions.count { |position| position["price"].blank? },
      events: unique_events.size,
      unknown_events: unknown_events,
      pending_trade_details: pending_trade_details,
      linked_accounts: linked_accounts_count,
      unlinked_accounts: unlinked_accounts_count
    }
  end

  def reconciliation_summary
    trade_republic_accounts.filter_map do |provider_account|
      account = provider_account.current_account
      # Without a reading there is nothing to reconcile against.
      next if account.blank? || provider_account.current_balance.nil?

      expected = provider_account.account_balance.to_d
      actual = account.balance.to_d
      difference = (expected - actual).abs
      {
        kind: provider_account.kind,
        account_id: account.id,
        expected: expected,
        actual: actual,
        difference: difference,
        reconciled: difference < BigDecimal("0.01")
      }
    end
  end

  def expense_summary(days: 30)
    entries = accounts.flat_map do |account|
      account.entries.where(source: "trade_republic", entryable_type: "Transaction")
        .where(date: days.days.ago.to_date..Date.current)
    end
    expenses = entries.select { |entry| entry.amount.to_d.positive? }

    {
      count: expenses.size,
      total: expenses.sum { |entry| entry.amount.to_d },
      days: days
    }
  end

  private

    # Runs after the commit, so the rows are read again under locks: a newer
    # login may have replaced the session, and a sync may be writing a joint one.
    def share_session_with_subject_items
      transaction do
        source = self.class.lock.find_by(id: id)
        next unless source

        subject_items.active.order(:id).lock.to_a.each do |item|
          if source.session_blob.present?
            item.update!(session_blob: source.session_blob, status: :good, pending_login_state: nil)
          else
            item.update!(session_blob: nil, status: :requires_update, pending_login_state: nil)
          end
        end
      end
    end

    def set_session_expires_at
      self.session_expires_at = session_configured? ? Provider::TradeRepublicSession.expires_at(session_blob) : nil
    end

    def schedule_sync_before_session_expires
      TradeRepublicPreExpirySyncJob.schedule_for(self)
    end
end
