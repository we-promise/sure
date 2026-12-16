# frozen_string_literal: true

# Fixed income (CDBs, Tesouro Direto, LCIs…) has no market price. Pluggy
# gives a unit price only on the days a movement happens and the days it
# reports the position, so between them Sure kept the last price it knew:
# a CDB bought two years ago stayed at its purchase price until the first
# sync, then jumped by everything it had earned.
#
# Between each two known unit prices of a fixed-income investment (a trade's
# price or a Pluggy holding's), this writes a price for every day in between,
# growing at the constant daily rate that joins them. Those prices are
# estimates, stored as carried forward so nothing reads them as quotes, and
# a day with a real quote keeps it and counts as a known price. The security
# is the position's own (DataHelpers#security_key), so one family's
# estimates never value another's holding.
class PluggyAccount::Investments::FixedIncomePricer
  include PluggyAccount::Investments::DataHelpers

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def price
    return 0 if account.nil?

    fixed_income_investments.sum { |investment| price_investment(investment) }
  end

  private

    def account
      @pluggy_account.current_account
    end

    def fixed_income_investments
      Array(@pluggy_account.raw_holdings_payload).select do |investment|
        investment.is_a?(Hash) && fixed_income?(investment) && investment["id"].present?
      end
    end

    def price_investment(investment)
      security = resolve_security(security_key(investment), investment)
      return 0 unless security

      quotes = Security::Price.where(security: security, currency: account.currency, carried_forward: false).pluck(:date, :price).to_h
      known = known_prices(security, quotes, investment)
      rows = known.each_cons(2).flat_map { |from, to| interpolate(security, from, to) }
      rows.reject! { |row| quotes.key?(row[:date]) }

      # The security is this position's alone, so every estimate on it is
      # this class's. One that is no longer between two known prices goes: a
      # day that now has a known price (stored prices rank above trade
      # prices, so the estimate would otherwise win), or one before the
      # first known price when that moved. Only what changed is written.
      estimates = Security::Price.where(security: security, currency: account.currency, carried_forward: true)
      stored = estimates.pluck(:date, :price).to_h
      estimates.where.not(date: rows.map { |row| row[:date] }).delete_all
      changed = rows.reject { |row| stored[row[:date]] == row[:price] }
      Security::Price.upsert_all(changed, unique_by: %i[security_id date currency]) if changed.any?
      changed.size
    end

    # The unit prices known for the security, by date: its real quotes, its
    # trades' and the Pluggy holdings', a later source winning a shared day.
    # A position bought before Pluggy's history has no trade, so its purchase
    # (Pluggy's purchaseDate, and amountOriginal over its units) starts it.
    def known_prices(security, quotes, investment)
      by_date = quotes.transform_values(&:to_d).select { |_date, price| price.positive? }
      trades = account.trades.where(security: security).includes(:entry).to_a
      trades.each do |trade|
        by_date[trade.entry.date] = trade.price.to_d if trade.price.to_d.positive?
      end
      if trades.empty? && (purchase = reported_purchase(investment))
        by_date[purchase[:date]] ||= purchase[:price]
      end
      account.holdings.where(security: security).where.not(account_provider_id: nil).each do |holding|
        by_date[holding.date] = holding.price.to_d if holding.price.to_d.positive?
      end
      by_date.sort_by(&:first)
    end

    def interpolate(security, (from_date, from_price), (to_date, to_price))
      days = (to_date - from_date).to_i
      return [] if days <= 1

      daily_rate = (to_price / from_price).to_f**(1.0 / days)
      (1...days).map do |offset|
        {
          security_id: security.id,
          date: from_date + offset,
          price: (from_price * daily_rate**offset).round(4),
          currency: account.currency,
          carried_forward: true,
          provisional: false
        }
      end
    end
end
