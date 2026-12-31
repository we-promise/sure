# frozen_string_literal: true

# Reads a BybitAccount's stored history as the movements it made: swaps of one
# coin for another (spot executions and converts), transfers in and out
# (deposits and withdrawals) and fees paid in a coin of their own.
#
# Every quantity is what actually moved, fee included: a buy whose fee Bybit
# takes in the coin bought receives that much less of it, and a sell whose fee
# is taken in the quote currency receives that much less of the quote.
class BybitAccount::Activity
  Swap = Data.define(:id, :time, :give_coin, :give_qty, :get_coin, :get_qty, :source) do
    def coins = [ give_coin, get_coin ]
  end
  Transfer = Data.define(:id, :time, :coin, :qty, :direction, :source)
  Fee = Data.define(:id, :time, :coin, :qty, :source)

  DEPOSIT_SUCCESS = [ 3, 70_012 ].freeze
  INTERNAL_DEPOSIT_SUCCESS = 2
  WITHDRAWAL_SUCCESS = %w[success BlockchainConfirmed].freeze

  # Quotes tried, longest first, on a symbol the instrument list no longer
  # carries (a delisted pair).
  KNOWN_QUOTES = %w[USDT USDC USDE EUR BTC ETH DAI BRL TRY PLN MNT].sort_by { |quote| -quote.length }.freeze

  def initialize(bybit_account)
    @payload = bybit_account.raw_transactions_payload || {}
    @instruments = bybit_account.raw_payload&.dig("instruments") || {}
  end

  def events
    @events ||= (executions + converts + deposits + internal_deposits + withdrawals).compact.select(&:time).sort_by(&:time)
  end

  # Milliseconds since the epoch, or seconds for the few fields Bybit sends
  # that way, as a time.
  def self.time_from(value)
    number = value.to_i
    return nil if number.zero?

    Time.zone.at(number > 10_000_000_000 ? number / 1000.0 : number)
  end

  private

    attr_reader :payload, :instruments

    def records(key)
      (payload[key] || {}).values
    end

    def executions
      records("executions").flat_map do |execution|
        base, quote = pair_for(execution["symbol"].to_s)
        side = execution["side"].to_s.downcase
        qty = execution["execQty"].to_d
        value = execution["execValue"].to_d
        next [] if base.blank? || quote.blank? || !%w[buy sell].include?(side) || qty.zero?

        fee = execution["execFee"].to_d.abs
        fee_coin = execution["feeCurrency"].to_s.upcase
        id = "bybit_exec_#{execution["execId"]}"
        time = self.class.time_from(execution["execTime"])
        base_fee = fee_coin == base ? fee : 0
        quote_fee = fee_coin == quote ? fee : 0

        swap = if side == "buy"
          Swap.new(id:, time:, give_coin: quote, give_qty: value + quote_fee, get_coin: base, get_qty: qty - base_fee, source: execution)
        else
          Swap.new(id:, time:, give_coin: base, give_qty: qty + base_fee, get_coin: quote, get_qty: value - quote_fee, source: execution)
        end

        other_fee = fee.positive? && fee_coin.present? && ![ base, quote ].include?(fee_coin)
        [ swap, (Fee.new(id: "#{id}_fee", time:, coin: fee_coin, qty: fee, source: execution) if other_fee) ]
      end
    end

    def converts
      records("converts").filter_map do |convert|
        next unless convert["exchangeStatus"] == "success"

        Swap.new(
          id: "bybit_convert_#{convert["exchangeTxId"]}",
          time: self.class.time_from(convert["createdAt"]),
          give_coin: convert["fromCoin"].to_s.upcase,
          give_qty: convert["fromAmount"].to_d,
          get_coin: convert["toCoin"].to_s.upcase,
          get_qty: convert["toAmount"].to_d,
          source: convert
        )
      end
    end

    def deposits
      records("deposits").filter_map do |deposit|
        next unless DEPOSIT_SUCCESS.include?(deposit["status"].to_i)

        transfer("bybit_deposit_#{deposit["id"]}", deposit, deposit["successAt"], :in)
      end
    end

    def internal_deposits
      records("internal_deposits").filter_map do |deposit|
        next unless deposit["status"].to_i == INTERNAL_DEPOSIT_SUCCESS

        transfer("bybit_internal_deposit_#{deposit["id"]}", deposit, deposit["createdTime"], :in)
      end
    end

    # The withdrawal fee is charged on top of the amount sent, so it is its own
    # movement and the withdrawal keeps the figure the receiving side sees.
    def withdrawals
      records("withdrawals").flat_map do |withdrawal|
        next [] unless WITHDRAWAL_SUCCESS.include?(withdrawal["status"].to_s)

        id = "bybit_withdrawal_#{withdrawal["withdrawId"]}"
        raw_time = withdrawal["updateTime"].presence || withdrawal["createTime"]
        fee = withdrawal["withdrawFee"].to_d.abs
        fee_event = Fee.new(id: "#{id}_fee", time: self.class.time_from(raw_time), coin: withdrawal["coin"].to_s.upcase, qty: fee, source: withdrawal) if fee.positive?

        [ transfer(id, withdrawal, raw_time, :out), fee_event ]
      end
    end

    def transfer(id, record, raw_time, direction)
      qty = record["amount"].to_d.abs
      return nil if qty.zero?

      Transfer.new(id:, time: self.class.time_from(raw_time), coin: record["coin"].to_s.upcase, qty:, direction:, source: record)
    end

    def pair_for(symbol)
      return instruments[symbol] if instruments[symbol].present?

      quote = KNOWN_QUOTES.find { |candidate| symbol.end_with?(candidate) && symbol.length > candidate.length }
      quote ? [ symbol.delete_suffix(quote), quote ] : [ nil, nil ]
    end
end
