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
# a day with a real quote keeps it: a security keyed by a bond's code may be
# shared, and its quotes count as known prices too.
class PluggyAccount::Investments::FixedIncomePricer
  include PluggyAccount::Investments::DataHelpers

  FIXED_INCOME_TYPES = %w[FIXED_INCOME].freeze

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
        investment.is_a?(Hash) && investment["type"].to_s.upcase.in?(FIXED_INCOME_TYPES) && investment["id"].present?
      end
    end

    def price_investment(investment)
      security = resolve_security(investment["code"] || investment["isin"] || investment["id"], investment)
      return 0 unless security

      quotes = Security::Price.where(security: security, currency: account.currency, carried_forward: false).pluck(:date, :price).to_h
      known = known_prices(security, quotes, investment)
      # A day that now has a known price (a trade or a position read since)
      # drops the estimate an earlier sync wrote for it: stored prices rank
      # above trade prices, so the estimate would otherwise win.
      Security::Price.where(security: security, currency: account.currency, carried_forward: true, date: known.map(&:first)).delete_all
      rows = known.each_cons(2).flat_map { |from, to| interpolate(security, from, to) }
      rows.reject! { |row| quotes.key?(row[:date]) }
      Security::Price.upsert_all(rows, unique_by: %i[security_id date currency]) if rows.any?
      rows.size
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
      if trades.empty? && (purchase = purchase_price(investment))
        by_date[purchase.first] ||= purchase.last
      end
      account.holdings.where(security: security).where.not(account_provider_id: nil).each do |holding|
        by_date[holding.date] = holding.price.to_d if holding.price.to_d.positive?
      end
      by_date.sort_by(&:first)
    end

    def purchase_price(investment)
      date = Date.iso8601(investment["purchaseDate"].to_s[0, 10]) rescue nil
      quantity = investment["quantity"].to_d
      original = investment["amountOriginal"].to_d
      return if date.nil? || !quantity.positive? || !original.positive?

      [ date, original / quantity ]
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
