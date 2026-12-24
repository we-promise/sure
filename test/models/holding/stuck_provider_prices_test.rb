require "test_helper"

# A provider can keep sending one price for a security day after day while the
# market moves. Those days are valued at the stored market price, and the
# account's daily reconciliations, which carry the provider's frozen total, no
# longer pin the balance to it.
class Holding::StuckProviderPricesTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Broker", balance: 1400, cash_balance: 500, currency: "USD", accountable: Investment.new)
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    @account_provider = AccountProvider.create!(account: @account, provider: coinstats_account)
    @security = Security.create!(ticker: "STUK", name: "Stuck Feed")
  end

  # 10 units and 500 cash. The provider's price was live at 101 six days ago,
  # then reported 100 from 5 days ago to yesterday, and 90 today; the market
  # fell 2 a day over the same days.
  def build_stuck_feed(provider_prices: { 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 90 },
                       market_prices: { 6 => 100, 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92, 0 => 90 },
                       currency: "USD")
    market_prices.each do |days_ago, price|
      Security::Price.create!(security: @security, date: days_ago.days.ago.to_date, price: price, currency: currency)
    end
    provider_prices.each do |days_ago, price|
      @account.holdings.create!(
        security: @security, date: days_ago.days.ago.to_date, qty: 10, price: price, amount: 10 * price,
        currency: currency, account_provider: @account_provider
      )
    end

    valuation(6.days.ago.to_date, 1500, "opening_anchor")
    # Each sync leaves the previous day's provider total as a reconciliation.
    provider_prices.select { |days_ago, _| (1..5).cover?(days_ago) }
      .each { |days_ago, price| valuation(days_ago.days.ago.to_date, 500 + 10 * price, "reconciliation") }
    valuation(Date.current, 500 + 10 * provider_prices[0], "current_anchor")
  end

  def valuation(date, amount, kind, origin: nil)
    @account.entries.create!(name: "Valuation", date: date, amount: amount, currency: "USD", entryable: Valuation.new(kind: kind, origin: origin))
  end

  # Replaces two days ago's reconciliation with one for 1800, which a skip
  # would turn into 1440: cash plus the repriced holdings.
  def replace_stuck_reconciliation(origin: nil, created_at: nil)
    @account.entries.find_by!(date: 2.days.ago.to_date).destroy!
    entry = valuation(2.days.ago.to_date, 1800, "reconciliation", origin: origin)
    entry.update_columns(created_at: created_at) if created_at
    entry
  end

  def sync
    Balance::Materializer.new(@account, strategy: :reverse).materialize_balances
  end

  def holding_on(days_ago)
    @account.holdings.find_by!(security: @security, date: days_ago.days.ago.to_date)
  end

  def balance_on(days_ago)
    @account.balances.find_by!(date: days_ago.days.ago.to_date).balance
  end

  test "values the days of a stuck provider price at the stored market price" do
    build_stuck_feed

    sync

    { 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92 }.each do |days_ago, market|
      holding = holding_on(days_ago)
      assert_equal market, holding.price, "price #{days_ago} days ago"
      assert_equal 10 * market, holding.amount, "amount #{days_ago} days ago"
      assert_equal 100, holding.provider_price, "provider price kept #{days_ago} days ago"
      assert_equal 10, holding.qty
      assert_equal @account_provider.id, holding.account_provider_id
    end
    assert_equal 90, holding_on(0).price
    assert_nil holding_on(0).provider_price
  end

  test "a stuck day's balance is cash plus the market-valued holdings, not the provider's total" do
    build_stuck_feed

    sync

    # Without the skip, each stuck day reads its reconciliation: 1500.
    assert_equal 1420, balance_on(1)
    assert_equal 1460, balance_on(3)
    assert_equal 1500, balance_on(5) # the market price matched the provider's that day
    assert_equal 1400, balance_on(0)

    day = 1.day.ago.to_date
    chart_value = @account.balance_series(period: Period.last_30_days).values.find { |v| v.date == day }.value
    assert_equal Money.new(1420, "USD"), chart_value
    net_worth = @family.balance_sheet.net_worth_series(period: Period.last_30_days).values.find { |v| v.date == day }.value
    assert_equal Money.new(1420, "USD"), net_worth
  end

  test "the stuck days stay corrected on the next sync" do
    build_stuck_feed

    sync
    sync

    assert_equal 92, holding_on(1).price
    assert_equal 1420, balance_on(1)
  end

  test "records one debug log entry per stuck run, once" do
    build_stuck_feed

    assert_difference -> { DebugLogEntry.where(category: "provider_sync", source: "Holding::StuckProviderPrices").count }, 1 do
      sync
    end
    entry = DebugLogEntry.where(source: "Holding::StuckProviderPrices").last
    assert_equal @account_provider.id, entry.account_provider_id
    assert_equal @security.id, entry.metadata["security_id"]
    assert_equal 5.days.ago.to_date.iso8601, entry.metadata["first_stuck_date"]

    assert_no_difference -> { DebugLogEntry.where(source: "Holding::StuckProviderPrices").count } do
      sync
    end
  end

  test "a reconciliation on a day that is not stuck still resets the balance" do
    build_stuck_feed(
      provider_prices: { 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 93, 0 => 90 },
      market_prices: { 6 => 100, 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92, 0 => 90 }
    )

    sync

    assert_equal 93, holding_on(1).price
    assert_nil holding_on(1).provider_price
    assert_equal 1430, balance_on(1)
  end

  test "a provider price held while the market price is also flat is not stuck" do
    build_stuck_feed(market_prices: { 6 => 100, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 90 })

    sync

    assert_nil holding_on(1).provider_price
    assert_equal 1500, balance_on(1)
  end

  test "a run shorter than the threshold is not stuck" do
    build_stuck_feed(
      provider_prices: { 5 => 100, 4 => 98, 3 => 97, 2 => 97, 1 => 92, 0 => 90 },
      market_prices: { 6 => 100, 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92, 0 => 90 }
    )

    sync

    assert_nil holding_on(2).provider_price
    assert_equal 970, holding_on(2).amount
  end

  test "a run at the threshold is stuck" do
    build_stuck_feed(
      provider_prices: { 5 => 100, 4 => 98, 3 => 97, 2 => 97, 1 => 97, 0 => 90 },
      market_prices: { 6 => 100, 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92, 0 => 90 }
    )

    sync

    assert_equal 940, holding_on(2).amount
    assert_equal 98, holding_on(4).price
  end

  test "only quoted market days count toward the threshold" do
    build_stuck_feed(
      provider_prices: { 5 => 100, 4 => 98, 3 => 97, 2 => 97, 1 => 97, 0 => 90 },
      market_prices: { 6 => 100, 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 94, 0 => 90 }
    )
    Security::Price.find_by!(security: @security, date: 1.day.ago.to_date).update!(carried_forward: true)

    sync

    assert_nil holding_on(2).provider_price
    assert_equal 970, holding_on(2).amount
  end

  test "a closed position's rows are not judged" do
    build_stuck_feed
    @account.holdings.where(security: @security).where.not(date: Date.current).update_all(qty: 0, amount: 0)

    assert_no_difference -> { DebugLogEntry.where(source: "Holding::StuckProviderPrices").count } do
      sync
    end
    assert_equal 100, holding_on(1).price
  end

  test "a security with no stored market price keeps the provider price" do
    build_stuck_feed(market_prices: {})

    sync

    assert_equal 100, holding_on(1).price
    assert_nil holding_on(1).provider_price
  end

  test "a market price in another currency is not used" do
    build_stuck_feed(market_prices: {})
    { 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92 }.each do |days_ago, price|
      Security::Price.create!(security: @security, date: days_ago.days.ago.to_date, price: price, currency: "EUR")
    end

    sync

    assert_equal 100, holding_on(1).price
  end

  test "today's provider row is never replaced" do
    build_stuck_feed(provider_prices: { 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 100 })

    sync

    assert_equal 100, holding_on(0).price
    assert_nil holding_on(0).provider_price
  end

  # The provider's price stays at 100 through today while its totals track
  # the market: cash 500 plus 10 units at the market price.
  test "a stuck run that continues into the latest snapshot keeps the provider's accurate totals" do
    build_stuck_feed(provider_prices: { 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 100 })
    { 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92, 0 => 90 }.each do |days_ago, market|
      @account.entries.valuations.find_by!(date: days_ago.days.ago.to_date).update!(amount: 500 + 10 * market)
    end

    sync

    assert_equal 1420, balance_on(1)
    assert_equal 100, holding_on(1).price
    assert_nil holding_on(1).provider_price
  end

  test "a stuck run that continues into the latest snapshot keeps the provider's frozen totals" do
    build_stuck_feed(provider_prices: { 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 100 })

    sync

    assert_equal 100, holding_on(1).price
    assert_equal 1500, balance_on(1)
  end

  test "a run that ended before the latest snapshot is repriced when the snapshot is back at its price" do
    build_stuck_feed(provider_prices: { 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 95, 1 => 95, 0 => 100 })

    sync

    assert_equal 96, holding_on(3).price
  end

  test "a stuck run that ends in a closed position in the latest snapshot is repriced" do
    build_stuck_feed(provider_prices: { 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 100 })
    holding_on(0).update_columns(qty: 0, amount: 0)

    sync

    assert_equal 92, holding_on(1).price
  end

  # A row of 0 units at the last price, as SnapTrade writes for a position
  # that has gone, between two days at 100 and one day at 100.
  test "a closed position splits a price run" do
    build_stuck_feed(provider_prices: { 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 93, 0 => 90 })
    holding_on(3).update_columns(qty: 0, amount: 0)

    sync

    assert_equal 100, holding_on(2).price
    assert_nil holding_on(2).provider_price
    assert_equal 100, holding_on(4).price
  end

  test "a run that ends in a closed position is still repriced" do
    build_stuck_feed(provider_prices: { 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 93, 0 => 90 })
    holding_on(2).update_columns(qty: 0, amount: 0)

    sync

    assert_equal 96, holding_on(3).price
    assert_equal 100, holding_on(2).price
  end

  # The closed row carries the last price, not a live one.
  test "a run that starts after a closed position is not repriced" do
    build_stuck_feed(provider_prices: { 6 => 100, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 90 })
    holding_on(6).update_columns(qty: 0, amount: 0)

    sync

    assert_equal 100, holding_on(1).price
    assert_nil holding_on(1).provider_price
  end

  # Friday's 101 is carried through the weekend; the provider reports 100
  # from Saturday, and every quote after it is 100.
  test "carried-forward prices alone do not make a run stuck" do
    build_stuck_feed(market_prices: { 6 => 101, 5 => 101, 4 => 101, 3 => 100, 2 => 100, 1 => 100, 0 => 90 })
    Security::Price.where(security: @security, date: [ 5.days.ago.to_date, 4.days.ago.to_date ]).update_all(carried_forward: true)

    sync

    assert_equal 100, holding_on(5).price
    assert_nil holding_on(3).provider_price
  end

  test "two distinct quoted prices with carried-forward days in the run are stuck" do
    build_stuck_feed(market_prices: { 6 => 100, 5 => 100, 4 => 100, 3 => 98, 2 => 98, 1 => 98, 0 => 90 })
    Security::Price.where(security: @security, date: [ 2.days.ago.to_date, 1.day.ago.to_date ]).update_all(carried_forward: true)

    sync

    assert_equal 98, holding_on(3).price
    assert_equal 98, holding_on(1).price
    assert_equal 100, holding_on(1).provider_price
  end

  test "a row the provider writes again is the provider's own" do
    build_stuck_feed
    sync

    imported = Account::ProviderImportAdapter.new(@account).import_holding(
      security: @security, quantity: 10, amount: 930, currency: "USD", date: 1.day.ago.to_date, price: 93,
      account_provider_id: @account_provider.id, source: "coinstats"
    )

    assert_nil imported.provider_amount
    assert_nil holding_on(1).provider_price
    assert_nil holding_on(1).provider_amount
    assert_equal 93, holding_on(1).price
  end

  test "the latest provider snapshot is never repriced, even when it is not dated today" do
    build_stuck_feed
    holding_on(0).destroy! # the provider has not reported today

    sync

    assert_equal 100, holding_on(1).price
    assert_nil holding_on(1).provider_price
    assert_equal 100, holding_on(2).price # the run is still frozen on it
  end

  test "a repriced row a provider adopts on a unique-index collision is the provider's own" do
    build_stuck_feed
    sync
    holding_on(1).update_columns(account_provider_id: nil)

    Account::ProviderImportAdapter.new(@account).import_holding(
      security: @security, quantity: 10, amount: 930, currency: "USD", date: 1.day.ago.to_date, price: 93,
      external_id: "stuk-1", account_provider_id: @account_provider.id, source: "coinstats"
    )

    holding = holding_on(1)
    assert_equal @account_provider.id, holding.account_provider_id
    assert_equal 93, holding.price
    assert_nil holding.provider_price
    assert_nil holding.provider_amount
  end

  test "an unlinked account's reconciliations apply again on the days that were repriced" do
    build_stuck_feed
    sync
    assert_equal 1420, balance_on(1)

    @family.coinstats_items.first.unlink_all!

    balance = Balance::ReverseCalculator.new(@account.reload).calculate.find { |b| b.date == 1.day.ago.to_date }
    assert_equal 1500, balance.balance
  end

  # A known limit of the skip: anything else the provider's total recorded
  # that day, such as a cash movement no transaction carries, is not counted.
  test "a cash change recorded only in a skipped provider total is not counted that day" do
    build_stuck_feed
    @account.entries.find_by!(date: 1.day.ago.to_date).update!(amount: 1550)

    sync

    assert_equal 1420, balance_on(1)
  end

  test "a reconciliation the user entered on a stuck day applies as typed" do
    build_stuck_feed
    replace_stuck_reconciliation(origin: "user")

    sync

    assert_equal 1800, balance_on(2)
  end

  test "a reconciliation the provider reported on a stuck day is skipped" do
    build_stuck_feed
    replace_stuck_reconciliation(origin: "provider", created_at: @account_provider.created_at - 1.day)

    sync

    assert_equal 1440, balance_on(2)
  end

  test "an unmarked reconciliation from before the account was linked is the user's" do
    build_stuck_feed
    replace_stuck_reconciliation(created_at: @account_provider.created_at - 1.second)

    sync

    assert_equal 1800, balance_on(2)
  end

  test "an unmarked reconciliation from while the account was linked is the provider's" do
    build_stuck_feed
    replace_stuck_reconciliation(created_at: @account_provider.created_at + 1.second)

    sync

    assert_equal 1440, balance_on(2)
  end

  test "an unmarked reconciliation from the moment of linking is the provider's" do
    build_stuck_feed
    replace_stuck_reconciliation(created_at: @account_provider.created_at)

    sync

    assert_equal 1440, balance_on(2)
  end

  test "an account linked to two providers is linked from the earlier link" do
    build_stuck_feed
    replace_stuck_reconciliation(created_at: @account_provider.created_at + 1.second)
    snaptrade_account = @family.snaptrade_items.create!(name: "SnapTrade", client_id: "c", consumer_key: "k")
      .snaptrade_accounts.create!(name: "Second", snaptrade_account_id: "second", currency: "USD")
    AccountProvider.create!(account: @account, provider: snaptrade_account).update_columns(created_at: @account_provider.created_at + 1.minute)

    sync

    assert_equal 1440, balance_on(2)
  end

  # A run is judged per security across the account's providers, so a run that
  # moves to a second provider is measured from the first one's live price.
  test "a run that moves to a second provider is measured from the first provider's live price" do
    build_stuck_feed
    snaptrade_account = @family.snaptrade_items.create!(name: "SnapTrade", client_id: "c", consumer_key: "k")
      .snaptrade_accounts.create!(name: "Second", snaptrade_account_id: "second", currency: "USD")
    second = AccountProvider.create!(account: @account, provider: snaptrade_account)
    @account.holdings.where(date: 5.days.ago.to_date..).update_all(account_provider_id: second.id)

    sync

    assert_equal 92, holding_on(1).price
    assert_equal 100, holding_on(5).provider_price
  end

  # An unlink deletes the link, so only the current one dates the account's
  # linking: a reconciliation from an earlier link reads as the user's.
  test "after a relink, an unmarked reconciliation from the earlier link is the user's" do
    build_stuck_feed
    entry = replace_stuck_reconciliation
    @account_provider.destroy!
    relinked = AccountProvider.create!(account: @account, provider: @family.coinstats_items.first.coinstats_accounts.create!(name: "Again", currency: "USD"))
    relinked.update_columns(created_at: entry.created_at + 1.second)
    @account.holdings.update_all(account_provider_id: relinked.id)

    sync

    assert_equal 92, holding_on(1).price
    assert_equal 1800, balance_on(2)
  end

  # The last live provider price is 200, six days ago.
  TOLERANCE_FEED = { 6 => 200, 5 => 199, 4 => 199, 3 => 199, 2 => 199, 1 => 199, 0 => 180 }.freeze

  test "a run whose market price was within the tolerance of the last live price is repriced" do
    build_stuck_feed(provider_prices: TOLERANCE_FEED, market_prices: { 6 => 190.2, 5 => 191, 4 => 190, 3 => 189, 2 => 188, 1 => 187, 0 => 180 })

    sync

    assert_equal 187, holding_on(1).price
    assert_equal 191, holding_on(5).price
  end

  test "a run whose market price was beyond the tolerance of the last live price keeps the provider price" do
    build_stuck_feed(provider_prices: TOLERANCE_FEED, market_prices: { 6 => 189.8, 5 => 191, 4 => 190, 3 => 189, 2 => 188, 1 => 187, 0 => 180 })

    sync

    assert_equal 199, holding_on(1).price
    assert_nil holding_on(1).provider_price
    assert_equal 2490, balance_on(1)
  end

  test "the gap is measured at the last live provider price, not where the run starts" do
    # The feed jumped to 106 and froze there, 6% from the market on its first day.
    build_stuck_feed(provider_prices: { 6 => 100, 5 => 106, 4 => 106, 3 => 106, 2 => 106, 1 => 106, 0 => 90 })

    sync

    assert_equal 92, holding_on(1).price
  end

  test "a run with no earlier provider price is not repriced" do
    build_stuck_feed(provider_prices: { 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 90 })

    sync

    assert_equal 100, holding_on(1).price
    assert_nil holding_on(1).provider_price
  end

  test "the last live price is measured against a quoted market price, not a carried-forward one" do
    build_stuck_feed(
      provider_prices: { 7 => 101, 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 90 },
      market_prices: { 7 => 100, 6 => 80, 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92, 0 => 90 }
    )
    Security::Price.find_by!(security: @security, date: 6.days.ago.to_date).update!(carried_forward: true)

    sync

    assert_equal 92, holding_on(1).price
  end

  test "the latest day of the earlier price is the one measured" do
    build_stuck_feed(
      provider_prices: { 7 => 101, 6 => 101, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 90 },
      market_prices: { 7 => 80, 6 => 100, 5 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92, 0 => 90 }
    )

    sync

    assert_equal 92, holding_on(1).price
  end

  test "an earlier price with no quoted market day is no anchor" do
    build_stuck_feed
    Security::Price.find_by!(security: @security, date: 6.days.ago.to_date).update!(carried_forward: true)

    sync

    assert_equal 100, holding_on(1).price
  end

  test "a market price for what is likely another security is not used" do
    build_stuck_feed(
      provider_prices: { 6 => 11, 5 => 10, 4 => 10, 3 => 10, 2 => 10, 1 => 10, 0 => 10 },
      market_prices: { 6 => 45, 5 => 45, 4 => 46, 3 => 47, 2 => 48, 1 => 49, 0 => 50 }
    )

    sync

    assert_equal 10, holding_on(1).price
    assert_nil holding_on(1).provider_price
  end

  test "a last live price of zero is no anchor" do
    build_stuck_feed(provider_prices: { 6 => 0, 5 => 100, 4 => 100, 3 => 100, 2 => 100, 1 => 100, 0 => 90 })

    sync

    assert_equal 100, holding_on(1).price
    assert_nil holding_on(1).provider_price
  end

  test "a row is given back its provider price once the market prices no longer show a stuck feed" do
    build_stuck_feed
    sync
    Security::Price.where(security: @security).update_all(price: 100)

    sync

    assert_equal 100, holding_on(1).price
    assert_equal 1000, holding_on(1).amount
    assert_nil holding_on(1).provider_price
  end

  # 10,000 units worth 10,123.40: the four-decimal price is 1.0123.
  test "a restored row gets the provider's own amount back" do
    build_stuck_feed(
      provider_prices: { 6 => BigDecimal("1.0124"), 5 => BigDecimal("1.0123"), 4 => BigDecimal("1.0123"), 3 => BigDecimal("1.0123"),
                         2 => BigDecimal("1.0123"), 1 => BigDecimal("1.0123"), 0 => BigDecimal("0.95") },
      market_prices: { 6 => BigDecimal("1.0124"), 5 => BigDecimal("1.0123"), 4 => 1, 3 => BigDecimal("0.99"),
                       2 => BigDecimal("0.98"), 1 => BigDecimal("0.97"), 0 => BigDecimal("0.95") }
    )
    holding_on(1).update_columns(qty: 10_000, amount: BigDecimal("10123.40"))
    sync
    sync
    assert_equal 9700, holding_on(1).amount
    Security::Price.where(security: @security).update_all(price: BigDecimal("1.0123"))

    sync

    assert_equal BigDecimal("1.0123"), holding_on(1).price
    assert_equal BigDecimal("10123.40"), holding_on(1).amount
    assert_nil holding_on(1).provider_amount
  end

  # A row repriced before provider_amount was kept has only provider_price.
  test "a restored row repriced without a provider amount gets qty x provider price back" do
    build_stuck_feed
    sync
    holding_on(1).update_columns(provider_amount: nil)
    Security::Price.where(security: @security).update_all(price: 100)

    sync

    assert_equal 100, holding_on(1).price
    assert_equal 1000, holding_on(1).amount
  end

  test "a row repriced without a provider amount and still stuck keeps the provider's figure, not Sure's" do
    build_stuck_feed
    sync
    holding_on(1).update_columns(provider_amount: nil)
    sync
    assert_equal 1000, holding_on(1).provider_amount
    Security::Price.where(security: @security).update_all(price: 100)

    sync

    assert_equal 1000, holding_on(1).amount
  end

  test "a repriced day whose holdings have no exchange rate is marked as valued at 1:1" do
    @account.update!(currency: "USD")
    build_stuck_feed(currency: "EUR")

    sync

    assert_equal 92, holding_on(1).price
    assert @account.balances.find_by!(date: 1.day.ago.to_date).holdings_valued_at_parity
  end

  def import_provider_holding(days_ago, qty:, price:)
    Account::ProviderImportAdapter.new(@account).import_holding(
      security: @security, quantity: qty, amount: qty * price, currency: "USD", date: days_ago.days.ago.to_date, price: price,
      account_provider_id: @account_provider.id, source: "coinstats"
    )
  end

  # A provider import that lands after the rows were read and before they are
  # written; the provider leaves provider_price nil, so only the price shows it.
  test "a provider price change between the read and the repricing is kept" do
    build_stuck_feed
    stuck_prices = Holding::StuckProviderPrices.new(@account)
    stuck_prices.send(:runs)
    import_provider_holding(1, qty: 10, price: 93)

    stuck_prices.apply!

    assert_equal 93, holding_on(1).price
    assert_equal 930, holding_on(1).amount
    assert_nil holding_on(1).provider_price
  end

  test "a provider quantity change between the read and the repricing is kept" do
    build_stuck_feed
    stuck_prices = Holding::StuckProviderPrices.new(@account)
    stuck_prices.send(:runs)
    import_provider_holding(1, qty: 12, price: 100)

    stuck_prices.apply!

    assert_equal 1200, holding_on(1).amount
    assert_equal 100, holding_on(1).price
    assert_nil holding_on(1).provider_price
  end

  test "a provider write between the read and a restore is kept" do
    build_stuck_feed
    sync
    Security::Price.where(security: @security).update_all(price: 100)
    stuck_prices = Holding::StuckProviderPrices.new(@account)
    stuck_prices.send(:runs)
    stuck_prices.send(:repriced_rows)
    import_provider_holding(1, qty: 10, price: 93)

    stuck_prices.apply!

    assert_equal 93, holding_on(1).price
    assert_equal 930, holding_on(1).amount
  end

  # Deleting today's row makes yesterday's, repriced on the first sync, the
  # latest snapshot, which is never judged; the run is then still frozen on it.
  test "a repriced row that becomes the latest snapshot gets its provider price back" do
    build_stuck_feed
    sync
    holding_on(0).destroy!

    sync

    assert_equal 100, holding_on(1).price
    assert_equal 1000, holding_on(1).amount
    assert_nil holding_on(1).provider_price
    assert_equal 100, holding_on(2).price
    assert_nil holding_on(2).provider_price
  end

  test "a run for other securities leaves this security's repriced rows alone" do
    build_stuck_feed
    sync
    other = Security.create!(ticker: "OTHR", name: "Other")

    Holding::StuckProviderPrices.new(@account, security_ids: [ other.id ]).apply!

    assert_equal 92, holding_on(1).price
    assert_equal 100, holding_on(1).provider_price
  end

  # The replay clears the marker on a day that is still stuck.
  test "a provider replaying a stuck day does not log the run again" do
    build_stuck_feed
    sync
    import_provider_holding(2, qty: 10, price: 100)

    assert_no_difference -> { DebugLogEntry.where(source: "Holding::StuckProviderPrices").count } do
      sync
    end
  end

  test "a stuck run that grows is logged again" do
    build_stuck_feed
    holding_on(1).destroy!
    sync
    import_provider_holding(1, qty: 10, price: 100)

    assert_difference -> { DebugLogEntry.where(source: "Holding::StuckProviderPrices").count }, 1 do
      sync
    end
    assert_equal 1.day.ago.to_date.iso8601, DebugLogEntry.where(source: "Holding::StuckProviderPrices").order(:created_at).last.metadata["last_stuck_date"]
  end

  test "a stuck run that gains an earlier market day is logged again" do
    build_stuck_feed(market_prices: { 6 => 100, 4 => 98, 3 => 96, 2 => 94, 1 => 92, 0 => 90 })
    sync
    Security::Price.create!(security: @security, date: 5.days.ago.to_date, price: 100, currency: "USD")

    assert_difference -> { DebugLogEntry.where(source: "Holding::StuckProviderPrices").count }, 1 do
      sync
    end
    assert_equal 5.days.ago.to_date.iso8601, DebugLogEntry.where(source: "Holding::StuckProviderPrices").order(:created_at).last.metadata["first_stuck_date"]
  end

  test "the same run logged for another account still logs for this one" do
    build_stuck_feed
    other = @family.accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Investment.new)
    DebugLogEntry.create!(
      category: "provider_sync", level: "warn", message: "Stuck", source: "Holding::StuckProviderPrices", account: other,
      metadata: { security_id: @security.id, currency: "USD", first_stuck_date: 5.days.ago.to_date.iso8601, last_stuck_date: 1.day.ago.to_date.iso8601 }
    )

    assert_difference -> { DebugLogEntry.where(source: "Holding::StuckProviderPrices", account: @account).count }, 1 do
      sync
    end
  end

  # An unlink that commits after the stuck days were read leaves the account
  # without a link while the calculation is still running.
  test "a legacy reconciliation on a stuck day stands when the link is gone mid-calculation" do
    build_stuck_feed
    sync
    @account.stubs(:account_providers).returns(AccountProvider.none)

    balance = Balance::ReverseCalculator.new(@account).calculate.find { |b| b.date == 1.day.ago.to_date }

    assert_equal 1500, balance.balance
  end

  # The row was read before a repricing wrote its provider price, so clearing
  # the provider price does not change the value the row was loaded with.
  test "import_holding clears a provider_price written after the row was loaded" do
    build_stuck_feed
    stale = holding_on(1)
    Holding.where(id: stale.id).update_all(price: 92, amount: 920, provider_price: 100, provider_amount: 1000)
    @account.holdings.stubs(:find_by).returns(stale)

    import_provider_holding(1, qty: 10, price: 93)

    @account.holdings.unstub(:find_by)
    assert_equal 93, holding_on(1).price
    assert_nil holding_on(1).provider_price
    assert_nil holding_on(1).provider_amount
  end

  test "import_holding of an unchanged price restores it on a row repriced after it was loaded" do
    build_stuck_feed
    stale = holding_on(1)
    Holding.where(id: stale.id).update_all(price: 92, amount: 920, provider_price: 100)
    @account.holdings.stubs(:find_by).returns(stale)

    import_provider_holding(1, qty: 10, price: 100)

    @account.holdings.unstub(:find_by)
    assert_equal 100, holding_on(1).price
    assert_equal 1000, holding_on(1).amount
    assert_nil holding_on(1).provider_price
  end

  test "an unchanged provider re-import leaves the row's updated_at alone" do
    build_stuck_feed
    row = holding_on(3)
    Holding.where(id: row.id).update_all(updated_at: 3.days.ago, provider_security_id: @security.id)

    assert_no_changes -> { holding_on(3).updated_at } do
      import_provider_holding(3, qty: 10, price: 100)
    end
  end

  # Loaded already repriced to 92, then repriced again to 91. The provider's
  # 92 matches the loaded price, so the save writes only the cleared marker.
  test "import_holding restores the provider's price on a row loaded repriced and repriced again" do
    build_stuck_feed
    Holding.where(id: holding_on(1).id).update_all(price: 92, amount: 920, provider_price: 100)
    stale = holding_on(1)
    Holding.where(id: stale.id).update_all(price: 91, amount: 910)
    @account.holdings.stubs(:find_by).returns(stale)

    import_provider_holding(1, qty: 10, price: 92)

    @account.holdings.unstub(:find_by)
    assert_equal 92, holding_on(1).price
    assert_equal 920, holding_on(1).amount
    assert_nil holding_on(1).provider_price
  end

  # Only a repricing sets the marker, so a row loaded without one and still
  # without one after the save is left to the save.
  test "import_holding leaves an unmarked row it loaded unmarked to the save" do
    build_stuck_feed
    stale = holding_on(1)
    Holding.where(id: stale.id).update_all(price: 95, amount: 950)
    @account.holdings.stubs(:find_by).returns(stale)

    import_provider_holding(1, qty: 10, price: 100)

    @account.holdings.unstub(:find_by)
    assert_equal 95, holding_on(1).price
    assert_equal 950, holding_on(1).amount
  end

  # Yesterday's row of the stuck security is repriced to 92 from the
  # provider's 100; the other security's row is reported at 50.
  def build_collision_on_a_repriced_day
    build_stuck_feed
    sync
    other = Security.create!(ticker: "OTHR", name: "Other")
    other_row = @account.holdings.create!(
      security: other, date: 1.day.ago.to_date, qty: 10, price: 50, amount: 500, currency: "USD", account_provider: @account_provider
    )
    [ other, other_row ]
  end

  test "a remap collision keeps both rows' reported value as the provider price" do
    other, other_row = build_collision_on_a_repriced_day

    other_row.remap_security!(@security)

    merged = holding_on(1)
    assert_equal 20, merged.qty
    assert_equal 75, merged.provider_price # (10 x 100 + 10 x 50) / 20
    assert_equal 1500, merged.provider_amount

    Security::Price.where(security: @security).update_all(price: 100)
    sync

    assert_equal 75, holding_on(1).reload.price
    assert_equal 1500, holding_on(1).amount
    assert_not Holding.exists?(security: other)
  end

  test "a remap collision with a row repriced without a provider amount sums the provider's amounts" do
    _other, other_row = build_collision_on_a_repriced_day
    holding_on(1).update_columns(provider_amount: nil)

    other_row.remap_security!(@security)

    assert_equal 1500, holding_on(1).provider_amount # 10 x 100 + 500, not Sure's 920 + 500
  end

  test "merge_holding_into! keeps a moved row's provider price" do
    other, other_row = build_collision_on_a_repriced_day
    holding_on(0).update_columns(security_id: other.id, provider_security_id: @security.id, security_locked: true)
    from = @account.holdings.find_by!(security: other, date: Date.current)

    Account::ProviderImportAdapter.new(@account).carry_corrections_back(from: from, date: 1.day.ago.to_date)

    merged = other_row.reload
    assert_not Holding.exists?(security: @security, date: 1.day.ago.to_date)
    assert_equal 20, merged.qty
    assert_equal 75, merged.provider_price
    assert_equal 1500, merged.provider_amount
  end

  test "a remap collision of two rows neither repriced has no provider price" do
    build_stuck_feed
    other = Security.create!(ticker: "OTHR", name: "Other")
    other_row = @account.holdings.create!(
      security: other, date: 1.day.ago.to_date, qty: 10, price: 50, amount: 500, currency: "USD", account_provider: @account_provider
    )

    other_row.remap_security!(@security)

    assert_equal 1500, holding_on(1).amount
    assert_nil holding_on(1).provider_price
    assert_nil holding_on(1).provider_amount
  end

  test "a remap collision whose weighted price would go negative keeps the target's reported price" do
    other, other_row = build_collision_on_a_repriced_day
    other_row.update_columns(qty: -9, price: 200, amount: -1800)

    other_row.remap_security!(@security)

    assert_equal 1, holding_on(1).qty
    assert_equal 100, holding_on(1).provider_price # not (10 x 100 - 9 x 200) / 1 = -800
  end

  test "a remap collision that nets to zero units has no provider price" do
    other, other_row = build_collision_on_a_repriced_day
    other_row.update_columns(qty: -10, amount: -500)

    other_row.remap_security!(@security)

    assert_equal 0, holding_on(1).qty
    assert_nil holding_on(1).provider_price
  end
end
