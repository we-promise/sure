require "test_helper"

class EquityGrant::SummaryTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
    @priced = @account.equity_grants.create!(ticker: "ACME", grant_identifier: "A")
    @soon = @priced.vests.create!(vest_date: Date.current + 30, units: 10)
    @unpriced = @account.equity_grants.create!(ticker: "OTHR", grant_identifier: "B")
    @unpriced.vests.create!(vest_date: Date.current + 60, units: 5)
    @unpriced.vests.create!(vest_date: Date.current + 90, units: 5)
    @security = Security.create!(ticker: "ACME", name: "Acme Corp")
    @security.prices.create!(date: Date.current, price: 100, currency: "USD")
    @priced.update_columns(security_id: @security.id)
  end

  test "what can't be valued is counted, not dropped from the totals" do
    unvested = summary.unvested_total
    assert_equal [ Money.new(1000, "USD"), 1 ], [ unvested.money, unvested.unvalued_count ]
    assert_not unvested.complete?

    next_year = summary.next_year_total
    assert_equal [ Money.new(1000, "USD"), 2 ], [ next_year.money, next_year.unvalued_count ]
  end

  test "a total is unknown when nothing in it can be valued, and zero when there is nothing in it" do
    @priced.destroy!
    assert_nil summary.unvested_total.money

    @unpriced.destroy!
    assert_equal Money.new(0, "USD"), summary.unvested_total.money
  end

  test "values are converted to the account's currency before they are added" do
    euro = Security.create!(ticker: "EURO", name: "Euro Corp")
    euro.prices.create!(date: Date.current, price: 50, currency: "EUR")
    @unpriced.update_columns(security_id: euro.id)
    ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.2)

    assert_equal Money.new(1000 + 10 * 50 * 1.2, "USD"), summary.unvested_total.money
  end

  test "upcoming vests are in date order and exclude forfeited ones" do
    assert_equal [ 30, 60, 90 ], summary.upcoming.map { |vest| (vest.vest_date - Date.current).to_i }

    @unpriced.update!(forfeited_on: Date.current)

    assert_equal [ @soon ], summary.upcoming
  end

  test "past vests are newest first, and the next 12 months stop there" do
    older = @priced.vests.create!(vest_date: Date.current - 60, units: 1)
    today = @priced.vests.create!(vest_date: Date.current, units: 1)
    @priced.vests.create!(vest_date: Date.current + 1.year + 1.day, units: 1)

    assert_equal [ today, older ], summary.past
    assert_equal 3, summary.next_year.size
    assert_equal 4, summary.upcoming.size
  end

  test "reads the grants, their vests, and their prices in one query each" do
    3.times { |index| @account.equity_grants.create!(ticker: "ACME", grant_identifier: "Q#{index}", security: @security).vests.create!(vest_date: Date.current + 5, units: 1) }
    account = Account.find(@account.id)

    assert_queries_count(3) { EquityGrant::Summary.new(account).then { |figures| [ figures.unvested_total, figures.next_year_total, figures.past ] } }
  end

  private
    def summary
      EquityGrant::Summary.new(Account.find(@account.id))
    end
end
