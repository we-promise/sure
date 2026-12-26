# frozen_string_literal: true

# What a wallet coin was worth on the days before it was linked, so its balance history
# follows the market between transactions. Later days are priced by each sync.
class CoinstatsAccount::PriceHistory
  CURRENCY = "USD"
  # How far rounding to the price column may move a price, as a share of it.
  MAX_ROUNDING = BigDecimal("0.01")
  # How far a stored price may be from this coin's, as a share of it, and still be taken for
  # the same coin's.
  MAX_DIFFERENCE = BigDecimal("0.25")

  # @param coinstats_account [CoinstatsAccount] A wallet coin with a linked account
  def initialize(coinstats_account)
    @coinstats_account = coinstats_account
  end

  # One chart covers a coin's whole history, so another is only needed once older
  # transactions turn up.
  def needed?
    return false unless coinstats_account.wallet_source? && security.present?

    imported_from = coinstats_account.raw_payload["price_history_from"]
    imported_from.blank? || Date.iso8601(imported_from) > from
  end

  # @param chart [Array<Array>] [ Unix timestamp, USD, ... ] rows, or none if there is no chart
  def store(chart)
    prices = chart_prices(chart)
    holding = account.holdings.where(security: security).order(:date).last

    if holding&.security_locked?
      # A security the user picked stays as it is, its prices too.
      prices = {}
    elsif !coinstats_account.own_security?(security) && !same_coin?(prices)
      # Nothing to move to a security of its own yet, so the next sync asks again.
      return if holding.nil?

      use_own_security(holding)
    end

    insert(storable_prices(prices)) unless provider_quotes?
    coinstats_account.update!(raw_payload: coinstats_account.raw_payload.merge("price_history_from" => from.iso8601))
  end

  private
    attr_reader :coinstats_account

    def account
      coinstats_account.current_account
    end

    # A wallet account holds one coin, so any of its trades has the security.
    def security
      @security ||= account.trades.find_by(entries: { source: "coinstats" })&.security
    end

    def from
      @from ||= account.start_date
    end

    def chart_prices(chart)
      chart.to_h { |timestamp, usd| [ Time.at(timestamp).utc.to_date, usd.to_d ] }.select { |_date, price| price.positive? }
    end

    # Securities are found by symbol, and different coins can share one. The prices stored
    # under it are this coin's if most of them are close to what it was worth on their day.
    # If it has no price for any of those days, or they are in another currency, they can't
    # be told to be its own.
    #
    # With none stored yet, the prices this coin stores make the security its own. A coin
    # that has none to store would be valued at those of whichever coin stores some later.
    def same_coin?(chart_prices)
      stored = security.prices.where("price > 0")
      return storable_prices(chart_prices).any? unless stored.exists?

      stored = stored.where(currency: CURRENCY).pluck(:date, :price).to_h
      known = known_prices(chart_prices).slice(*stored.keys)
      known.any? && known.count { |date, price| close?(stored[date], price) } * 2 >= known.size
    end

    def close?(stored, price)
      (stored - price).abs <= [ price * MAX_DIFFERENCE, 10.to_d**-price_scale ].max
    end

    # What the coin was worth when it moved, over its chart and now. The first is known
    # even for a coin without a chart.
    def known_prices(chart_prices)
      movement_prices = account.trades.where(security: security, currency: CURRENCY).where("trades.price > 0")
        .joins(:entry).pluck("entries.date", "trades.price").to_h
      current_price = coinstats_account.asset_price(currency: CURRENCY).to_d

      movement_prices.merge(chart_prices).merge(Date.current => current_price).select { |_date, price| price.positive? }
    end

    # Moves the coin off the security it shares. CoinStats reports it under its own from
    # then on, so this is not a change of the user's to carry forward or to reset.
    def use_own_security(holding)
      own_security = Security.find_or_create_by!(ticker: coinstats_account.own_security_ticker(security)) do |new_security|
        new_security.assign_attributes(name: coinstats_account.asset_name, offline: true)
      end

      Holding.transaction do
        holding.remap_security!(own_security)
        account.holdings.where(security: own_security)
          .update_all(provider_security_id: own_security.id, security_locked: false, updated_at: Time.current)
      end
      @security = own_security
    end

    # The days before the coin was linked, at prices the column can hold.
    def storable_prices(prices)
      prices.select { |date, price| date >= from && date < Date.current && storable?(price) }
    end

    # The column would value a coin worth a fraction of a cent at zero or far off. Such a
    # coin keeps the prices of its own transactions.
    def storable?(price)
      stored = price.round(price_scale)
      stored.positive? && (stored - price).abs <= price * MAX_ROUNDING
    end

    def price_scale
      Security::Price.columns_hash["price"].scale
    end

    # A coin that a securities provider quotes is priced by it, as with on-chain wallets.
    def provider_quotes?
      security.prices.where(carried_forward: false, provisional: false).exists?
    end

    # Stored as provisional, like other fallback prices, so they never count as quotes, and
    # don't replace prices already there.
    def insert(prices)
      return if prices.empty?

      Security::Price.insert_all(
        prices.map do |date, price|
          { security_id: security.id, date: date, price: price, currency: CURRENCY, provisional: true, carried_forward: true }
        end,
        unique_by: %i[security_id date currency]
      )
    end
end
