# Represents a CoinStats-backed synced account.
# This may be a wallet-scoped asset row or a consolidated exchange portfolio.
class CoinstatsAccount < ApplicationRecord
  include CurrencyNormalizable, Encryptable
  include CoinstatsAccount::ValueHelpers
  include CoinstatsAccount::SourceClassification
  include CoinstatsAccount::BalanceInference

  # Encrypt raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  # How much of a position must have been bought for its average price to stand for all of it.
  # The rest can be interest, which adds coins in small amounts.
  MIN_BOUGHT_SHARE = BigDecimal("0.99")

  belongs_to :coinstats_item

  # Association through account_providers (standard pattern for all providers)
  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :account_id, uniqueness: { scope: [ :coinstats_item_id, :wallet_address ], allow_nil: true }

  # Alias for compatibility with provider adapter pattern
  alias_method :current_account, :account

  # Securities are found by symbol, which different coins can share. A coin that can't share
  # the security of its symbol is held under this ticker instead.
  def own_security_ticker(shared_security)
    "#{shared_security.ticker}:#{account_id}".upcase
  end

  # Whether the security is one own_security_ticker named for this coin. A coin ID can equal
  # its symbol, so the shared security's ticker can end the same way.
  def own_security?(security)
    security.ticker.count(":") > 1 && security.ticker.upcase.end_with?(":#{account_id}".upcase)
  end

  # Updates account with latest balance data from CoinStats API.
  # @param account_snapshot [Hash] Normalized balance data from API
  def upsert_coinstats_snapshot!(account_snapshot)
    snapshot = account_snapshot.with_indifferent_access

    attrs = {
      current_balance: snapshot[:balance] || snapshot[:current_balance] || inferred_current_balance(snapshot),
      currency: inferred_currency(snapshot) || parse_currency(snapshot[:currency]) || "USD",
      name: snapshot[:name],
      account_status: snapshot[:status],
      provider: snapshot[:provider],
      institution_metadata: {
        logo: snapshot[:institution_logo]
      }.compact,
      raw_payload: account_snapshot
    }

    attrs[:account_id] = snapshot[:id].to_s if snapshot[:id].present? && account_id.blank?

    update!(attrs)
  end

  # Stores the average price paid for a wallet coin, which wallet balances don't include.
  # @param average_buy [Hash, nil] Price by currency code, or nil when CoinStats doesn't know it
  # @param bought_quantity [BigDecimal, nil] How many of the coins held were bought, which
  #   are the ones the average is of
  def update_average_buy!(average_buy, bought_quantity: nil)
    update!(raw_payload: raw_payload.to_h.with_indifferent_access.merge(
      averageBuy: average_buy,
      average_buy_updated_on: Date.current.iso8601,
      average_buy_quantity: bought_still_held(bought_quantity)
    ))
  end

  # Coins sold since the average was read are counted as bought ones, so coins that arrive
  # before the next read can't take their place. A coin missing from the balances is sold.
  # @param bought [String, BigDecimal, nil] How many of the coins held were bought, as stored or read
  # @param payload [Hash] Snapshot with the quantity held now
  # @return [String, nil]
  def bought_still_held(bought, payload = raw_payload)
    return bought&.to_s if bought.blank?

    [ bought.to_d, asset_quantity(payload) ].min.to_s
  end

  # Coins that arrive before the average is read again may not have been bought, so it
  # stands for the position only while nearly all of what is held was bought.
  def average_buy_outgrown?
    bought = raw_payload.to_h.with_indifferent_access[:average_buy_quantity]
    bought.present? && bought.to_d < asset_quantity * MIN_BOUGHT_SHARE
  end

  def average_buy_updated_today?
    raw_payload.to_h.with_indifferent_access[:average_buy_updated_on] == Date.current.iso8601
  end

  # Stores transaction data from CoinStats API for later processing.
  # @param transactions_snapshot [Hash, Array] Raw transactions response or array
  def upsert_coinstats_transactions_snapshot!(transactions_snapshot)
    transactions_array = if transactions_snapshot.is_a?(Hash)
      snapshot = transactions_snapshot.with_indifferent_access
      snapshot[:result] || []
    elsif transactions_snapshot.is_a?(Array)
      transactions_snapshot
    else
      []
    end

    assign_attributes(raw_transactions_payload: transactions_array)
    save!
  end
end
