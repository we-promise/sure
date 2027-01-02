# The figures the Equity grants tab shows for one account: unvested value,
# what vests in the next 12 months, the next vest, and the vest lists. Values
# are converted to the account currency one by one; one without a price, a
# strike, or an exchange rate is counted rather than dropped, so a partial
# total says so.
class EquityGrant::Summary
  Total = Data.define(:money, :unvalued_count) do
    def complete? = unvalued_count.zero?
  end

  attr_reader :account, :as_of, :grants

  def initialize(account, as_of: Date.current)
    @account = account
    @as_of = as_of
    @grants = account.equity_grants.includes(:vests).ordered.to_a
    EquityGrant.load_latest_prices(@grants)
  end

  def any? = grants.any?

  def labels = @labels ||= EquityGrant.labels(grants)

  def upcoming
    @upcoming ||= vests.reject { |vest| vest.vest_date <= as_of || vest.forfeited? }
  end

  def past
    @past ||= vests.select { |vest| vest.vested?(as_of: as_of) }.reverse
  end

  def next_year
    upcoming.select { |vest| vest.vest_date <= as_of + 1.year }
  end

  def unvested_units = grants.sum { |grant| grant.unvested_units(as_of: as_of) }

  # Unvalued ones are counted per grant here, and per vest in next_year_total.
  def unvested_total
    total(grants.select { |grant| grant.unvested_units(as_of: as_of).positive? }.map { |grant| grant.unvested_value(as_of: as_of) })
  end

  def next_year_total = total(next_year.map(&:estimated_value))

  private
    def vests
      @vests ||= grants.flat_map(&:vests).sort_by(&:vest_date)
    end

    def total(values)
      converted = values.map { |value| in_account_currency(value) }
      known = converted.compact
      money = known.sum(Money.new(0, account.currency)) if known.any? || values.empty?

      Total.new(money: money, unvalued_count: converted.count(&:nil?))
    end

    def in_account_currency(value)
      value&.exchange_to(account.currency, date: as_of)
    rescue Money::ConversionError
      nil
    end
end
