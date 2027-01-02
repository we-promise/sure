# frozen_string_literal: true

# Prices a Bybit connection's coins in USD, at the time of the sync.
#
# A USD stablecoin is worth one dollar and fiat is priced from Sure's exchange
# rates. Any other coin takes the last price of its USDT spot pair on Bybit,
# then its USDC pair, then the USD value the unified wallet reports for it.
# A coin none of these price -- delisted, or migrated to a new ticker -- is kept
# with its balance and marked missing, and is worth nothing in the total until
# it can be priced.
class BybitAccount::AssetPricer
  def initialize(tickers:, unified_usd_values: {})
    @tickers = tickers
    @unified_usd_values = unified_usd_values
  end

  # Unified and Funding balances by coin, in; one asset per coin held, out.
  def price(unified_balances, fund_balances)
    (unified_balances.keys | fund_balances.keys).filter_map do |coin|
      unified = unified_balances.fetch(coin, 0).to_d
      fund = fund_balances.fetch(coin, 0).to_d
      balance = unified + fund
      next if coin.blank? || balance.zero?

      price_usd, status = price_for(coin, unified)
      {
        "symbol" => coin,
        "balance" => balance.to_s("F"),
        "unified_balance" => unified.to_s("F"),
        "fund_balance" => fund.to_s("F"),
        "price_usd" => price_usd&.to_s("F"),
        "amount_usd" => (price_usd ? (balance * price_usd).round(2) : 0.to_d).to_s("F"),
        "price_status" => status
      }
    end
  end

  private

    attr_reader :tickers, :unified_usd_values

    def price_for(coin, unified_balance)
      return [ 1.to_d, "exact" ] if BybitAccount.usd_stablecoin?(coin)
      return fiat_price(coin) if BybitAccount.fiat?(coin)

      pair_price = %w[USDT USDC].lazy.filter_map { |quote| tickers["#{coin}#{quote}"].presence&.to_d }.find(&:positive?)
      return [ pair_price, "exact" ] if pair_price

      usd_value = unified_usd_values[coin]
      return [ (usd_value / unified_balance).round(10), "exact" ] if usd_value&.positive? && unified_balance.positive?

      [ nil, "missing" ]
    end

    def fiat_price(coin)
      rate = ExchangeRate.find_or_fetch_rate(from: coin, to: "USD", date: Date.current)
      return [ nil, "missing" ] unless rate

      [ rate.rate.to_d, rate.date == Date.current ? "exact" : "stale" ]
    end
end
