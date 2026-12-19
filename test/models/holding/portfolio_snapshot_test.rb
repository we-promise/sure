require "test_helper"

class Holding::PortfolioSnapshotTest < ActiveSupport::TestCase
  include EntriesTestHelper
  setup do
    @account = accounts(:investment)
    @aapl = securities(:aapl)
    @msft = securities(:msft)
  end

  test "captures the most recent holding quantities for each security" do
    # Clear any existing data
    @account.holdings.destroy_all
    @account.entries.destroy_all

    # Create some trades to establish which securities are in the portfolio
    create_trade(@aapl, account: @account, qty: 10, price: 100, date: 5.days.ago)
    create_trade(@msft, account: @account, qty: 30, price: 200, date: 5.days.ago)

    # Create holdings for AAPL at different dates
    @account.holdings.create!(security: @aapl, date: 3.days.ago, qty: 10, price: 100, amount: 1000, currency: "USD")
    @account.holdings.create!(security: @aapl, date: 1.day.ago, qty: 20, price: 150, amount: 3000, currency: "USD")

    # Create holdings for MSFT at different dates
    @account.holdings.create!(security: @msft, date: 5.days.ago, qty: 30, price: 200, amount: 6000, currency: "USD")
    @account.holdings.create!(security: @msft, date: 2.days.ago, qty: 40, price: 250, amount: 10000, currency: "USD")

    snapshot = Holding::PortfolioSnapshot.new(@account)
    portfolio = snapshot.to_h

    assert_equal 2, portfolio.size
    assert_equal 20, portfolio[@aapl.id]
    assert_equal 40, portfolio[@msft.id]
  end

  test "includes securities from trades with zero quantities when no holdings exist" do
    # Clear any existing data
    @account.holdings.destroy_all
    @account.entries.destroy_all

    # Create a trade to establish AAPL is in the portfolio
    create_trade(@aapl, account: @account, qty: 10, price: 100, date: 5.days.ago)

    snapshot = Holding::PortfolioSnapshot.new(@account)
    portfolio = snapshot.to_h

    assert_equal 1, portfolio.size
    assert_equal 0, portfolio[@aapl.id]
  end

  test "prefers the latest provider snapshot over newer calculated holdings" do
    @account.holdings.destroy_all
    @account.entries.destroy_all

    create_trade(@aapl, account: @account, qty: 10, price: 100, date: 5.days.ago)
    create_trade(@msft, account: @account, qty: 5, price: 200, date: 5.days.ago)

    coinstats_item = @account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = AccountProvider.create!(account: @account, provider: coinstats_account)

    @account.holdings.create!(
      security: @aapl,
      date: 1.day.ago,
      qty: 10,
      price: 100,
      amount: 1000,
      currency: "USD",
      account_provider: account_provider
    )

    @account.holdings.create!(
      security: @msft,
      date: Date.current,
      qty: 5,
      price: 200,
      amount: 1000,
      currency: "USD"
    )

    portfolio = Holding::PortfolioSnapshot.new(@account).to_h

    assert_equal 2, portfolio.size
    assert_equal 10, portfolio[@aapl.id]
    assert_equal 0, portfolio[@msft.id]
  end

  test "a newer zero row from one provider wins over an older row in another currency from a different provider" do
    @account.holdings.destroy_all
    @account.entries.destroy_all
    provider_a = AccountProvider.create!(account: @account, provider: mercury_accounts(:checking_account))
    coinstats_item = @account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider B", currency: "USD")
    provider_b = AccountProvider.create!(account: @account, provider: coinstats_account)

    @account.holdings.create!(security: @aapl, date: 1.day.ago.to_date, qty: 15, price: 100, amount: 1500, currency: "EUR", account_provider: provider_a, external_id: "a_eur")
    @account.holdings.create!(security: @aapl, date: Date.current, qty: 0, price: 0, amount: 0, currency: "USD", account_provider: provider_b, external_id: "b_usd")

    snapshot = Holding::PortfolioSnapshot.new(@account)
    assert_equal({ @aapl.id => 0 }, snapshot.to_h)
    assert_equal({ @aapl.id => Date.current }, snapshot.effective_dates)
  end
end
