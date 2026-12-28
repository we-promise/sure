require "test_helper"

class InvestmentStatement::ComparisonAccountsTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper
  include SqlQueryCapture

  setup do
    @family = families(:empty)
    @period = Period.custom(start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 31))
    travel_to Date.new(2026, 6, 1)
  end

  test "the largest accounts by value on the period's last day, largest first" do
    { "Three" => 300, "One" => 100, "Six" => 600, "Two" => 200, "Five" => 500, "Four" => 400 }.each { |name, value| broker(name, value) }

    assert_equal %w[Six Five Four Three Two], picks
    assert_equal %w[Six Five], picks(limit: 2)
  end

  # Later than the period, or earlier than a newer row in it, is not the
  # value on its last day.
  test "the value is the last one on or before the period's last day" do
    rose = broker("Rose", 100, date: Date.new(2026, 3, 10))
    lay_balance account: rose, date: Date.new(2026, 3, 31), opening: 900, closing: 900
    fell = broker("Fell", 5_000, date: Date.new(2026, 3, 10))
    lay_balance account: fell, date: Date.new(2026, 3, 30), opening: 300, closing: 300
    grew_later = broker("Grew later", 500, date: Date.new(2026, 3, 15))
    lay_balance account: grew_later, date: Date.new(2026, 4, 1), opening: 9_000, closing: 9_000

    assert_equal [ "Rose", "Grew later", "Fell" ], picks
  end

  test "a foreign account is ranked by its value in the family currency at that day's rate" do
    set_rate from: "EUR", to: "USD", date: Date.new(2026, 3, 31), rate: 2
    set_rate from: "EUR", to: "USD", date: Date.new(2026, 6, 1), rate: 0.1
    broker("Dollar", 150)
    broker("Euro", 100, currency: "EUR")

    assert_equal %w[Euro Dollar], picks
  end

  # Ranking runs in a page view, so it reads stored rates and asks nobody.
  test "an account with no stored rate comes last, and no rate is fetched for it" do
    ExchangeRate.expects(:rates_for).never
    ExchangeRate.expects(:find_or_fetch_rate).never
    broker("Yen", 1_000_000, currency: "JPY")
    broker("Small", 1)
    broker("Large", 2)

    assert_equal %w[Large Small Yen], picks
    assert_equal %w[Large Small], picks(limit: 2)
  end

  # None of these has a line to draw, so none takes a place from one that has.
  test "an account with fewer than two days of balances, or nothing held, takes no place" do
    broker("Small", 1)
    broker("Smaller", 0.5)
    create_portfolio_account(family: @family, name: "Unsynced")
    lay_balance account: create_portfolio_account(family: @family, name: "One day"), date: Date.new(2026, 3, 31), opening: 900, closing: 900
    before = create_portfolio_account(family: @family, name: "One day of two in the period")
    [ Date.new(2026, 2, 28), Date.new(2026, 3, 1) ].each { |date| lay_balance account: before, date: date, opening: 900, closing: 900 }
    broker("Empty", 0)
    emptied = broker("Emptied", 0)
    lay_balance account: emptied, date: Date.new(2026, 3, 5), opening: 700, closing: 0, cash_flow: -700

    assert_equal %w[Small Smaller Emptied], picks
    assert_equal %w[Small Smaller], picks(limit: 2)
  end

  test "equal values are ordered by name, then by id, whatever order the accounts load in" do
    tied = [ broker("Same", 100), broker("Same", 100), broker("Alpha", 100) ]
    expected = [ tied.last.id, *tied.first(2).map(&:id).sort ]

    [ tied, tied.reverse ].each do |accounts|
      statement = InvestmentStatement.new(@family, user: nil)
      statement.historical_scope.stubs(:accounts).returns(accounts)
      assert_equal expected, statement.comparison_accounts(period: @period).map(&:id)
    end
  end

  # Disabled on the 31st, an account's history stops on the 30th. Disabled on
  # the 1st of April, it still covers the period.
  test "an account whose history stops before the period's last day is left out" do
    broker("Open", 100)
    closed = broker("Closed", 900)
    closed.update!(status: "disabled", disabled_at: Time.zone.local(2026, 3, 31, 12))
    assert_equal %w[Open], picks

    closed.update!(disabled_at: Time.zone.local(2026, 4, 1, 12))
    assert_equal %w[Closed Open], picks
  end

  # The series stops at today, so a closed account's history is measured
  # against today even when the period runs past it.
  test "a period that ends after today is ranked as of today" do
    broker("Open", 100)
    set_rate from: "EUR", to: "USD", date: Date.current, rate: 2
    broker("Euro", 100, currency: "EUR")
    @period = Period.custom(start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 12, 31))
    set_rate from: "EUR", to: "USD", date: Date.current + 1, rate: 0.1

    assert_equal %w[Euro Open], picks
  end

  test "a balance row in another currency does not rank the account" do
    set_rate from: "EUR", to: "USD", date: Date.new(2026, 3, 31), rate: 1
    broker("Dollar", 200)
    broker("Tiny", 50)
    switched = broker("Switched", 100, date: Date.new(2026, 3, 30))
    switched.balances.create!(date: Date.new(2026, 3, 31), currency: "EUR", balance: 9_000, start_non_cash_balance: 9_000)

    assert_equal %w[Dollar Switched Tiny], picks
  end

  test "only accounts the viewer counts, within the statement's own accounts" do
    family = families(:dylan_family)
    admin, member = users(:family_admin), users(:family_member)
    mine = broker("Mine", 100, family: family, owner: admin)
    broker("Theirs", 900, family: family, owner: member)
    broker("Elsewhere", 900)

    names = InvestmentStatement.new(family, user: admin).comparison_accounts(period: @period, limit: 50).map(&:name)
    assert_includes names, "Mine"
    assert_empty names & %w[Theirs Elsewhere]

    assert_equal %w[Mine], InvestmentStatement.new(family, user: admin, account_ids: [ mine.id ]).comparison_accounts(period: @period).map(&:name)
  end

  test "a family with no investment account has none" do
    assert_empty picks
  end

  test "one account is returned without being ranked" do
    broker("Only", 100)
    statement = InvestmentStatement.new(@family, user: nil)
    statement.expects(:closing_values).never

    assert_equal [ "Only" ], statement.comparison_accounts(period: @period).map(&:name)
  end

  test "the number of queries does not grow with the accounts" do
    2.times { |i| broker("Broker #{i}", 100) }
    two = capture_sql_queries { picks }.size
    6.times { |i| broker("More #{i}", 100) }

    assert_equal two, capture_sql_queries { picks }.size
  end

  private
    def picks(**options)
      InvestmentStatement.new(@family, user: nil).comparison_accounts(period: @period, **options).map(&:name)
    end

    def broker(name, value, currency: "USD", date: Date.new(2026, 3, 31), family: @family, owner: nil)
      create_portfolio_account(family: family, name: name, currency: currency).tap do |account|
        account.update!(owner: owner) if owner
        [ date - 1, date ].each { |day| lay_balance account: account, date: day, opening: value, closing: value }
      end
    end
end
