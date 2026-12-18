# frozen_string_literal: true

# What a wallet transaction did to one of the wallet's coins: how much of it came in or
# went out, and what one was worth at the time.
class CoinstatsEntry::WalletMovement
  OUTGOING_TYPES = %w[sent send sell withdraw transfer_out swap_out].freeze

  # @param transaction [Hash] Raw transaction from /wallet/transactions
  # @return [ActiveSupport::TimeWithZone, nil] When it was made, if its date can be read
  def self.time_of(transaction)
    date = transaction[:date] || transaction["date"]
    date.is_a?(Numeric) ? Time.zone.at(date) : Time.zone.parse(date.to_s)
  rescue ArgumentError, RangeError
    nil
  end

  # @param transaction [Hash] Raw transaction from /wallet/transactions
  # @param coinstats_account [CoinstatsAccount] The wallet coin to look for
  def initialize(transaction, coinstats_account:)
    @transaction = transaction.with_indifferent_access
    @coinstats_account = coinstats_account
  end

  # The signed change in the coin. CoinStats leaves the network fee out of the amount sent.
  def quantity
    transferred - fee
  end

  # How much came in or went out, network fee aside. Zero if the coin only paid the fee.
  def transferred
    @transferred ||= moved.sum { |leg| leg[:count].to_d }
  end

  def fee
    @fee ||= fees.sum { |leg| leg[:count].to_d.abs }
  end

  # USD value of one coin when the transaction was made, or zero if CoinStats had no price.
  def price
    priced = (moved + fees).select { |leg| leg[:count].to_d.nonzero? && leg[:totalWorth].to_d.nonzero? }
    return 0.to_d if priced.empty?

    priced.sum { |leg| leg[:totalWorth].to_d.abs } / priced.sum { |leg| leg[:count].to_d.abs }
  end

  def symbol
    (moved + fees).filter_map { |leg| leg.dig(:coin, :symbol).presence }.first
  end

  private
    attr_reader :transaction, :coinstats_account

    # A failed transaction moves nothing but its fee, and coins flagged as spam may not exist.
    def moved
      @moved ||= transaction[:status] == "failed" ? [] : items.select { |leg| own_coin?(leg) && !leg[:isSpam] }
    end

    def fees
      @fees ||= [ transaction[:fee] ].compact.select { |leg| own_coin?(leg) }
    end

    # Both sides of a swap are listed, as is each transfer of a transaction that made several.
    def items
      listed = Array(transaction[:transactions]).flat_map { |group| Array(group[:items]) }
      listed.presence || [ summary ].compact
    end

    # What's left to go by in a transaction without items. Its value is today's, not that day's.
    def summary
      coin = transaction[:coinData]
      return if coin.blank?

      count = coin[:count].to_d
      { coin: coin, count: outgoing? ? -count.abs : count }.with_indifferent_access
    end

    # Whether the type says coins were sent, which the summary's count may not.
    def outgoing?
      OUTGOING_TYPES.include?((transaction[:type] || transaction[:transactionType]).to_s.downcase)
    end

    # Coins share symbols, so the symbol only decides when there is no coin ID to go by.
    def own_coin?(leg)
      coin = leg[:coin] || {}
      id = coin[:id].presence || coin[:identifier].presence
      return id.casecmp?(coinstats_account.account_id) if id && coinstats_account.account_id.present?

      coin[:symbol].present? && coin[:symbol].casecmp?(coinstats_account.asset_symbol)
    end
end
