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
  has_many :bitcoin_wallet_sources, dependent: :destroy
  has_many :bitcoin_wallet_addresses, dependent: :destroy
  has_many :bitcoin_wallet_transactions, dependent: :destroy

  enum :status, { discovering: "discovering", preview: "preview", active: "active", failed: "failed" }, prefix: true
  validates :account_id, uniqueness: true
  validate :eligible_account

  # The last complete explorer read can precede completion of its account sync.
  def last_synced_at
    self[:last_synced_at]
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
    update!(status: :discovering)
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

  private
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
