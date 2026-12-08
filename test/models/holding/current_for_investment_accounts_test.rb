require "test_helper"

class Holding::CurrentForInvestmentAccountsTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(
      name: "Investment",
      balance: 2100,
      currency: "USD",
      accountable: Investment.new
    )
  end

  test "returns the latest holding per security for a manual account" do
    security = Security.create!(ticker: "AAPL", name: "Apple")
    create_holding_for_security(security, date: 2.days.ago.to_date, qty: 1)
    latest = create_holding_for_security(security, date: Date.current, qty: 2)

    assert_equal [ latest.id ], described_query.pluck(:id)
  end

  test "excludes foreign-currency holdings for a manual account" do
    security = Security.create!(ticker: "AAPL", name: "Apple")
    usd_holding = create_holding_for_security(security, date: 1.day.ago.to_date)
    create_holding_for_security(security, date: Date.current, currency: "EUR")

    assert_equal [ usd_holding.id ], described_query.pluck(:id)
  end

  test "omits a security whose latest holding has zero quantity" do
    security = Security.create!(ticker: "AAPL", name: "Apple")
    create_holding_for_security(security, date: 1.day.ago.to_date, qty: 5)
    create_holding_for_security(security, date: Date.current, qty: 0)

    assert_empty described_query.pluck(:id)
  end

  private
    # Defaults to the setup account.
    def described_query(account_ids = [ @account.id ])
      Holding::CurrentForInvestmentAccounts.new(account_ids).relation
    end

    # A USD investment account with no provider link.
    def create_manual_account
      @family.accounts.create!(
        name: "Manual investment",
        balance: 1000,
        currency: "USD",
        accountable: Investment.new
      )
    end

    # Creates a new security for ticker, then a holding of it.
    def create_holding(ticker, date:, account_provider: nil)
      security = Security.create!(ticker: ticker, name: ticker)
      create_holding_for_security(security, date: date, account_provider: account_provider)
    end

    # Holding priced at 100, so amount = qty * 100.
    def create_holding_for_security(security, date:, qty: 1, currency: "USD", account: @account, account_provider: nil)
      account.holdings.create!(
        security: security,
        date: date,
        qty: qty,
        price: 100,
        amount: qty * 100,
        currency: currency,
        account_provider: account_provider
      )
    end
end
