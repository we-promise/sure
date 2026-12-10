# frozen_string_literal: true

class BitcoinWalletAccount < ApplicationRecord
  include Syncable

  ROUTINE_LOOKAHEAD = 20
  FULL_RESCAN_INTERVAL = 1.day
  # Tickers a wallet may track.
  BTC_TICKER = /\A(?:CRYPTO:)?(?:BTC|XBT)(?:-?USD)?\z/

  belongs_to :onchain_wallet_item
  belongs_to :account
  belongs_to :security
  delegate :family, to: :onchain_wallet_item
  has_one :account_provider, as: :provider, dependent: :destroy
  has_many :bitcoin_wallet_sources, dependent: :destroy
  has_many :bitcoin_wallet_addresses, dependent: :destroy
  has_many :bitcoin_wallet_transactions, dependent: :destroy

  enum :status, { discovering: "discovering", preview: "preview", active: "active", failed: "failed" }, prefix: true
  validates :account_id, uniqueness: true
  validate :eligible_account
  scope :linked, -> { joins(:account_provider) }

  # The last complete explorer read can precede completion of its account sync.
  def last_synced_at
    self[:last_synced_at]
  end

  def quantity
    balance_sats.to_d / 100_000_000
  end

  def current_account
    account if account_provider.present?
  end

  def connect!
    Time.use_zone(Time.find_zone(family.timezone) || Time.zone) { connect_in_family_zone! }
  end

  def connect_in_family_zone!
    return if account_provider.present?
    raise ArgumentError, "Complete wallet discovery before connecting" unless status_preview? && !stale?

    processor = BitcoinWalletAccount::Processor.new(self)
    processor.prepare_prices
    with_lock do
      return if account_provider.present?
      raise ArgumentError, "Complete wallet discovery before connecting" unless status_preview? && !stale?

      account.lock!
      raise ArgumentError, "Connect Bitcoin only to a manual Crypto account" unless valid?
      create_account_provider!(account: account)
      account.reset_provider_adapters
      bitcoin_wallet_transactions.where(present: true).update_all(baseline: true)
      update!(baseline_at: Time.current, status: :active)
      processor.process(prepare_prices: false)
    end
  end

  def disconnect!
    Time.use_zone(Time.find_zone(family.timezone) || Time.zone) do
      with_lock do
        account.lock!
        settled = settle_published_quantity!
        # Replay while the provider link can still distinguish snapshots from manual holdings.
        materialize_balances! if settled || pending_materialization_start_date
        destroy!
        account.reset_provider_adapters
      end
    end
  end

  def stale?
    status_failed? || read_outdated?
  end

  def read_outdated?
    last_synced_at.nil? || last_synced_at < 2.hours.ago
  end

  def record_reconciliation!(price:, quantity: self.quantity, date: Date.current)
    recorded = account.trades.quantity_as_of(security, date)
    difference = quantity - recorded
    return if difference.zero?

    Account::ProviderImportAdapter.new(account).import_trade(
      security: security, quantity: difference, price: price, amount: 0, currency: account.currency,
      date: date, source: "bitcoin_wallet_reconciliation",
      external_id: "bitcoin_wallet_#{id}_reconciliation_#{SecureRandom.uuid}",
      name: I18n.t("bitcoin_wallet.reconciliation", locale: account.family.locale),
      activity_label: Trade::TRANSFER_LABEL, extra: { "balance_adjustment" => true }
    )
  end

  # Keep the previous valuation until the first BTC price is available.
  def initial_valuation_pending?
    account_provider && !account_provider.holdings.exists?
  end

  # The caller holds the wallet lock during sync publication and consumption.
  # Keep the window until balances commit so a lost job cannot lose ledger history.
  def materialize_balances!(window_start_date: nil)
    window = [ account.materialization_window(window_start_date), pending_materialization_start_date ].compact.min
    Balance::Materializer.new(account, strategy: account.balance_calculation_strategy,
      window_start_date: window).materialize_balances
    update!(pending_materialization_start_date: nil) if pending_materialization_start_date
  end

  def pending_quantity
    bitcoin_wallet_transactions.where(present: true, confirmed: false).sum(:amount_sats).to_d / 100_000_000
  end

  # Reopen each HD branch after its highest used address, preserving cached
  # addresses so later receives and change are found. Routine syncs probe a
  # standard-size window. Once a day the branch is rescanned from its start,
  # so a deposit to a skipped address below the highest used one is found.
  def restart_discovery!(full: false)
    bitcoin_wallet_sources.where(kind: "bip84").each do |source|
      last_full = source.discovery["full_scan_at"]&.then { |value| Time.zone.parse(value) }
      full_scan = full || last_full.nil? || last_full < FULL_RESCAN_INTERVAL.ago
      skipped = full_scan ? 0 : [ source.gap_limit - ROUTINE_LOOKAHEAD, 0 ].max
      state = [ 0, 1 ].to_h do |branch|
        highest = bitcoin_wallet_addresses.where(bitcoin_wallet_source: source, branch: branch, used: true).maximum(:address_index)
        start_index = full_scan || highest.nil? ? 0 : highest + 1
        [ branch.to_s, { "start_index" => start_index, "index" => start_index, "gap" => skipped, "gap_limit" => source.gap_limit } ]
      end
      state["full_scan_at"] = full_scan ? Time.current.iso8601 : source.discovery["full_scan_at"]
      source.update!(discovery: state)
    end
  end

  # Queue discovery of a new source set from the start of each branch.
  def sources_changed!
    update!(status: :discovering, needs_reconciliation: account_provider.present?)
    restart_discovery!(full: true)
    sync_later
  end

  # Publish completion after all account materialization children have finished.
  def perform_post_sync(_sync = nil)
    account.broadcast_refresh
    onchain_wallet_item.broadcast_sync_complete
  end

  # Refresh the account's existing sync status presentation.
  def broadcast_sync_complete
    account.broadcast_refresh
  end

  private :connect_in_family_zone!

  private
    # The journal takes over from the published position once the link is gone.
    # A manual trade that came due since the last publication never moved that
    # position, so offset it on its own date. Returns whether anything changed.
    def settle_published_quantity!
      published = account_provider&.holdings&.where(date: ..Date.current)&.order(:date)&.last
      return false unless published

      due_dates = account.entries.where(entryable: account.trades.where(security: security),
        date: published.date.next_day..Date.current).distinct.pluck(:date).sort
      processor = BitcoinWalletAccount::Processor.new(self)
      [ published.date, *due_dates ].filter_map do |date|
        record_reconciliation!(price: processor.price_on(date) || published.price, quantity: published.qty, date: date)
      end.any?
    end

    # Running reads cannot absorb source edits, and cancelling a parent stales
    # its pending reads, so a request reuses only a pending read with the same
    # parent (or none).
    def coalescible_syncs(parent_sync: nil)
      syncs.visible.pending.where(parent_id: parent_sync&.id)
    end

    # Restrict tracking to a manual same-family Crypto account and a BTC
    # security: the wallet must be the account's only provider.
    def eligible_account
      return if account.nil? || onchain_wallet_item.nil?
      errors.add(:account, :invalid) unless account.family_id == onchain_wallet_item.family_id && account.accountable_type == "Crypto"
      # Serialize new wallet links with AccountProvider's exclusive-writer check.
      Account.where(id: account_id).lock.pick(:id) if new_record? || will_save_change_to_account_id?
      other_links = account.account_providers.where.not(provider_type: self.class.name)
      errors.add(:account, :linked) if other_links.exists? || account.plaid_account_id || account.simplefin_account_id
      return if security.nil?
      errors.add(:security, :invalid) unless security.ticker.to_s.upcase.match?(BTC_TICKER)
    end
end
