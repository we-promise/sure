require "test_helper"
require "ostruct"

class Security::ProviderSwitchTest < ActiveSupport::TestCase
  include ProviderTestHelper

  # Answers every price request with `prices` (date => price), in USD.
  class FakeProvider
    attr_reader :requests, :start_dates

    def initialize(prices)
      @prices = prices
      @requests = []
      @start_dates = []
    end

    def fetch_security_prices(symbol:, exchange_operating_mic:, start_date:, end_date:)
      @requests << [ symbol, exchange_operating_mic ]
      @start_dates << start_date
      rows = @prices.filter_map do |date, price|
        OpenStruct.new(symbol: symbol, date: date, price: price, currency: "USD") if date.between?(start_date, end_date)
      end
      Provider::Response.new(success?: true, data: rows, error: nil)
    end
  end

  setup do
    @user = users(:family_admin)
    @account = accounts(:investment)
    @security = securities(:aapl)
    @security.update!(price_provider: "yahoo_finance")
    @security.prices.delete_all
    @security.prices.create!(date: 3.days.ago.to_date, price: 999, currency: "USD")

    stub_securities_providers("yahoo_finance", "eodhd")
    @eodhd = FakeProvider.new((10.days.ago.to_date..Date.current).index_with { 200 })
    Security.stubs(:provider_for).returns(nil)
    Security.stubs(:provider_for).with("eodhd").returns(@eodhd)
    Security.stubs(:provider_for).with("yahoo_finance").returns(FakeProvider.new({}))
  end

  test "a listing the new provider shares replaces the security's price history" do
    switch = switch_to("AAPL", "XNAS")

    assert switch.in_place?
    assert switch.save, switch.error.inspect

    @security.reload
    assert_equal "eodhd", @security.price_provider
    assert_equal [ 200 ], @security.prices.distinct.pluck(:price).map(&:to_i), "the old provider's prices are gone"
    assert_equal [ [ "AAPL", "XNAS" ] ], @eodhd.requests.uniq
  end

  test "prices from before the new provider's history are kept" do
    @security.prices.create!(date: 60.days.ago.to_date, price: 700, currency: "USD")
    @security.prices.create!(date: 2.days.ago.to_date, price: 999, currency: "GBP")

    switch = switch_to("AAPL", "XNAS")
    assert switch.save, switch.error.inspect

    earlier, replaced = @security.prices.order(:date).partition { |price| price.date < 10.days.ago.to_date }
    assert_equal [ [ 60.days.ago.to_date, 700 ] ], earlier.map { |price| [ price.date, price.price.to_i ] }
    assert_equal [ [ 200, "USD" ] ], replaced.map { |price| [ price.price.to_i, price.currency ] }.uniq,
      "no old price is left where the new provider has its own"
  end

  test "joining a listing already on the provider keeps its prices and fills only the gaps" do
    target = shared_target(price_provider: "eodhd")

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert switch.save, switch.error.inspect
    assert_equal 50, target.prices.find_by!(date: 3.days.ago.to_date).price.to_i, "a close other accounts were valued at stays"
    assert_equal 200, target.prices.find_by!(date: 1.day.ago.to_date).price.to_i
    assert_equal target, @account.holdings.find_by!(security: target).security
  end

  test "joining a listing that follows the default provider does not pin it" do
    Security.stubs(:providers).returns([ @eodhd ])
    Security.stubs(:provider_key_for).with(@eodhd).returns("eodhd")
    target = shared_target(price_provider: nil)

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert switch.save, switch.error.inspect
    assert_nil target.reload.price_provider
    assert_equal 50, target.prices.find_by!(date: 3.days.ago.to_date).price.to_i
  end

  test "a holding moved to another listing after the first check is not switched" do
    holding = @account.holdings.find_by!(security: @security)
    switch = Security::ProviderSwitch.new(@security, ticker: "AAPL", exchange_operating_mic: "XNAS", provider: "eodhd", user: @user, holding: holding)
    before_locking(switch) { raw_update(holding, security_id: securities(:msft).id) }

    assert_not switch.save
    assert_equal :holding_changed, switch.error
    assert_equal "yahoo_finance", @security.reload.price_provider
  end

  test "a listing other families hold keeps its provider" do
    other = families(:empty).accounts.create!(name: "Other Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    other.holdings.create!(security: @security, date: Date.current, qty: 1, price: 999, amount: 999, currency: "USD")

    switch = switch_to("AAPL", "XNAS")

    assert_not switch.save
    assert_equal :shared, switch.error
    assert_equal "yahoo_finance", @security.reload.price_provider
    assert_equal [ 999 ], @security.prices.pluck(:price).map(&:to_i)
  end

  test "a provider with no prices changes nothing" do
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new({}))

    switch = switch_to("AAPL", "XNAS")

    assert_difference -> { DebugLogEntry.count }, 1 do
      assert_not switch.save
    end
    assert_equal :no_prices, switch.error
    assert_equal "yahoo_finance", @security.reload.price_provider
    assert_equal [ 999 ], @security.prices.pluck(:price).map(&:to_i)
  end

  test "a provider that stopped quoting does not replace recent prices" do
    @security.prices.create!(date: 60.days.ago.to_date, price: 700, currency: "USD")
    @account.entries.create!(name: "Old buy", date: 90.days.ago.to_date, amount: 100, currency: "USD",
      entryable: Trade.new(security: @security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy"))
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new((80.days.ago.to_date..40.days.ago.to_date).index_with { 200 }))

    assert_no_difference -> { @security.prices.count } do
      switch = switch_to("AAPL", "XNAS")
      assert_not switch.save
      assert_equal :stale_prices, switch.error
    end

    assert_equal "yahoo_finance", @security.reload.price_provider
    assert_equal 999, @security.prices.find_by!(date: 3.days.ago.to_date).price.to_i
  end

  test "an exchange the new provider does not tell apart is the same listing" do
    eodhd = Provider::Eodhd.new("test_api_key")
    eodhd.stubs(:fetch_security_prices).with { |**args| @eodhd_exchange = args[:exchange_operating_mic] }.returns(
      Provider::Response.new(success?: true, error: nil,
        data: [ OpenStruct.new(symbol: "AAPL", date: Date.current, price: 200, currency: "USD") ])
    )
    Security.stubs(:provider_for).with("eodhd").returns(eodhd)

    switch = switch_to("AAPL", "XNYS")
    assert switch.in_place?
    assert switch.save, switch.error.inspect

    assert_equal [ "XNAS", "eodhd" ], @security.reload.slice(:exchange_operating_mic, :price_provider).values
    assert_equal "XNAS", @eodhd_exchange
    assert_not switch_to("AAPL", "XLON").in_place?
  end

  test "a legacy exchange code is the same listing as its current one" do
    @security.update_columns(exchange_operating_mic: "WAR")

    assert switch_to("AAPL", "XWAR").in_place?
  end

  test "a listing under another ticker takes this family's holdings and trades" do
    other = families(:empty).accounts.create!(name: "Other Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    other.holdings.create!(security: @security, date: Date.current, qty: 1, price: 999, amount: 999, currency: "USD")
    trade_ids = @account.trades.where(security: @security).pluck(:id)

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert_not switch.in_place?
    assert_equal [ @account ], switch.accounts
    assert switch.save, switch.error.inspect

    target = Security.find_by!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND")
    assert_equal "eodhd", target.price_provider
    assert_equal "Apple", target.name
    assert target.prices.exists?
    assert_not @account.holdings.where(security: @security).exists?
    assert_equal trade_ids.sort, Trade.where(security: target).pluck(:id).sort
    assert other.holdings.where(security: @security).exists?, "another family keeps the old listing"
    assert_equal "yahoo_finance", @security.reload.price_provider
  end

  test "closes entered by hand are kept and the provider fills the dates around them" do
    @security.update!(price_provider: nil, offline: true, offline_reason: nil)
    @security.prices.delete_all
    @security.prices.create!(date: 1.day.ago.to_date, price: 150, currency: "USD", manual: true)

    assert switch_to("AAPL", "XNAS").save

    assert_equal 150, @security.prices.find_by!(date: 1.day.ago.to_date).price.to_i, "the hand-entered close stays"
    assert_equal 200, @security.prices.find_by!(date: Date.current).price.to_i, "the provider fills the next day"
    assert_not @security.reload.offline?
  end

  test "closes entered by hand survive a second switch, and imported ones do not" do
    @security.update!(price_provider: nil, offline: true, offline_reason: nil)
    @security.prices.delete_all
    @security.prices.create!(date: 3.days.ago.to_date, price: 150, currency: "USD", manual: true)
    assert switch_to("AAPL", "XNAS").save

    yahoo = FakeProvider.new((10.days.ago.to_date..Date.current).index_with { 300 })
    Security.stubs(:provider_for).with("yahoo_finance").returns(yahoo)
    @security = Security.find(@security.id)
    switch = switch_to("AAPL", "XNAS", provider: "yahoo_finance")

    assert switch.save, switch.error.inspect
    by_date = @security.prices.pluck(:date, :price).to_h.transform_values(&:to_i)
    assert_equal 150, by_date.delete(3.days.ago.to_date)
    assert_equal [ 300 ], by_date.values.uniq
  end

  test "an old hand-entered close does not stand in for the imported prices after it" do
    @security.prices.create!(date: 60.days.ago.to_date, price: 150, currency: "USD", manual: true)
    @security.prices.create!(date: 40.days.ago.to_date, price: 700, currency: "USD")

    switch = switch_to("AAPL", "XNAS")

    assert switch.save, switch.error.inspect
    assert_equal 150, @security.prices.find_by!(date: 60.days.ago.to_date).price.to_i
    assert_equal 700, @security.prices.find_by!(date: 40.days.ago.to_date).price.to_i
    assert_equal 200, @security.prices.find_by!(date: 3.days.ago.to_date).price.to_i
  end

  test "a provider that only quotes zero does not take over a hand-entered listing" do
    @security.update!(price_provider: nil, offline: true, offline_reason: nil)
    @security.prices.delete_all
    (10.days.ago.to_date..1.day.ago.to_date).each { |date| @security.prices.create!(date: date, price: 150, currency: "USD", manual: true) }
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new((10.days.ago.to_date..Date.current).index_with { 0 }))

    switch = switch_to("AAPL", "XNAS")

    assert_not switch.save
    assert_equal :no_prices, switch.error
    assert @security.reload.offline?
    assert_not @security.prices.exists?(date: Date.current), "the last close is not carried forward as if it were quoted"
  end

  test "joining a listing leaves its provisional and carried-forward prices alone" do
    target = shared_target(price_provider: "eodhd")
    carried = target.prices.create!(date: 1.day.ago.to_date, price: 50, currency: "USD", provisional: true, carried_forward: true)

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert switch.save, switch.error.inspect
    assert_equal [ 50, true ], [ carried.reload.price.to_i, carried.provisional ]
    assert_equal 200, target.prices.find_by!(date: Date.current).price.to_i
  end

  test "a connected account with trades but no holdings yet keeps the old listing" do
    linked = extra_account("Connected account")
    item = @user.family.simplefin_items.create!(name: "SimpleFIN", access_url: "https://example.com/access")
    entry = linked.entries.create!(name: "Buy", date: 2.days.ago.to_date, amount: 1000, currency: "USD",
                                   entryable: Trade.new(security: @security, qty: 5, price: 200, currency: "USD"))
    AccountProvider.create!(account: linked, provider: item.simplefin_accounts.create!(
      name: "Broker", account_id: "sf_switch", currency: "USD", account_type: "investment", current_balance: 0
    ))

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert_equal [ @account ], switch.moving_accounts
    assert switch.save, switch.error.inspect
    assert_equal @security, entry.entryable.reload.security
  end

  test "a listing priced by the default provider counts as another family's feed" do
    Security.stubs(:providers).returns([ FakeProvider.new({}) ])
    target = Security.create!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND", name: "Apple fund", price_provider: nil)
    target.prices.create!(date: 3.days.ago.to_date, price: 50, currency: "USD")
    other = families(:empty).accounts.create!(name: "Other Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    other.holdings.create!(security: target, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert_not switch.save
    assert_equal :shared, switch.error
    assert_nil target.reload.price_provider
    assert_equal [ 50 ], target.prices.pluck(:price).map(&:to_i)
  end

  test "a listing with only hand-entered closes needs the provider's prices" do
    target = Security.create!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND", name: "Apple fund", offline: true)
    target.prices.create!(date: 3.days.ago.to_date, price: 50, currency: "USD", manual: true)
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new({}))

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert_not switch.save
    assert_equal :no_prices, switch.error
    assert target.reload.offline?
    assert @account.holdings.where(security: @security).exists?, "the holdings stay where they were"
  end

  test "an account already on the listing is recalculated over its own history too" do
    target = Security.create!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND", name: "Apple fund", price_provider: "yahoo_finance")
    target.prices.create!(date: 3.days.ago.to_date, price: 50, currency: "USD")
    holder = @user.family.accounts.create!(name: "Fund account", owner: @user, balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    holder.entries.create!(name: "Buy", date: 60.days.ago.to_date, amount: 500, currency: "USD",
                           entryable: Trade.new(security: target, qty: 10, price: 50, currency: "USD"))
    @eodhd = FakeProvider.new((90.days.ago.to_date..Date.current).index_with { 200 })
    Security.stubs(:provider_for).with("eodhd").returns(@eodhd)
    materializer = stub(materialize_balances: nil)
    Balance::Materializer.stubs(:new).returns(materializer)
    Balance::Materializer.expects(:new).with(holder, strategy: :forward, security_ids: [ target.id ]).once.returns(materializer)

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert_includes switch.accounts, holder
    assert switch.save, switch.error.inspect
    assert_operator @eodhd.start_dates.min, :<=, 60.days.ago.to_date
    assert_equal [ 200 ], target.prices.distinct.pluck(:price).map(&:to_i), "the old provider's prices are gone"
  end

  test "an account with trades but no holdings yet moves too" do
    trader = @user.family.accounts.create!(name: "New account", owner: @user, balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    entry = trader.entries.create!(name: "Buy", date: 2.days.ago.to_date, amount: 1000, currency: "USD",
                                   entryable: Trade.new(security: @security, qty: 5, price: 200, currency: "USD"))
    Balance::Materializer.any_instance.stubs(:materialize_balances)

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert_includes switch.moving_accounts, trader
    assert switch.save, switch.error.inspect
    assert_equal "AAPL.EUFUND", entry.entryable.reload.security.ticker
  end

  test "an unexpected failure rolls back and is logged for support" do
    Balance::Materializer.any_instance.stubs(:materialize_balances).raises(RuntimeError, "boom")

    assert_difference -> { DebugLogEntry.count }, 1 do
      assert_raises(RuntimeError) { switch_to("AAPL", "XNAS").save }
    end
    assert_equal "yahoo_finance", DebugLogEntry.order(:created_at).last.metadata["previous_provider"],
      "the log names the provider before the switch, not the one it tried"
    assert_equal "yahoo_finance", @security.reload.price_provider
    assert_equal [ 999 ], @security.prices.pluck(:price).map(&:to_i)
  end

  test "switching to the provider already in use is refused" do
    switch = switch_to("AAPL", "XNAS", provider: "yahoo_finance")

    assert_not switch.save
    assert_equal :unchanged, switch.error
  end

  test "a provider that is not enabled is refused" do
    switch = switch_to("AAPL", "XNAS", provider: "tiingo")

    assert_not switch.save
    assert_equal :provider_unavailable, switch.error
  end

  test "hand-entered closes on every date still let a provider with prices take over" do
    @security.update!(price_provider: nil, offline: true, offline_reason: nil)
    @security.prices.delete_all
    (10.days.ago.to_date..Date.current).each { |date| @security.prices.create!(date: date, price: 150, currency: "USD", manual: true) }

    switch = switch_to("AAPL", "XNAS")

    assert switch.save, switch.error.inspect
    assert_equal [ 150 ], @security.prices.distinct.pluck(:price).map(&:to_i), "no hand-entered close is overwritten"
    assert_equal "eodhd", @security.reload.price_provider
  end

  test "earlier prices are kept when hand-entered closes cover every date the new provider quotes" do
    @security.prices.delete_all
    @security.prices.create!(date: 60.days.ago.to_date, price: 700, currency: "USD")
    (10.days.ago.to_date..Date.current).each { |date| @security.prices.create!(date: date, price: 150, currency: "USD", manual: true) }

    switch = switch_to("AAPL", "XNAS")

    assert switch.save, switch.error.inspect
    assert_equal 700, @security.prices.find_by!(date: 60.days.ago.to_date).price.to_i,
      "the close from before the new provider's history is put back"
    assert_equal [ 150 ], @security.prices.where(date: 10.days.ago.to_date..).distinct.pluck(:price).map(&:to_i)
  end

  test "a quote hidden by a hand-entered close still marks where the new history starts" do
    @security.prices.delete_all
    @security.prices.create!(date: 20.days.ago.to_date, price: 700, currency: "USD")
    @security.prices.create!(date: 15.days.ago.to_date, price: 700, currency: "USD")
    @security.prices.create!(date: 7.days.ago.to_date, price: 700, currency: "USD")
    @security.prices.create!(date: 10.days.ago.to_date, price: 150, currency: "USD", manual: true)
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new(
      { 15.days.ago.to_date => 0, 10.days.ago.to_date => 200 }.merge((5.days.ago.to_date..Date.current).index_with { 200 })
    ))

    switch = switch_to("AAPL", "XNAS")

    assert switch.save, switch.error.inspect
    by_date = @security.prices.pluck(:date, :price).to_h.transform_values(&:to_i)
    assert_equal 700, by_date[20.days.ago.to_date], "a close from before the first quote is put back"
    assert_equal 700, by_date[15.days.ago.to_date], "a zero quote does not start the history"
    assert_equal 150, by_date[10.days.ago.to_date]
    assert_equal 150, by_date[7.days.ago.to_date], "the new history carries the hand-entered close, not the old price"
    assert_equal 200, by_date[5.days.ago.to_date]
  end

  test "a failed fetch does not let hand-entered closes stand in for the provider's history" do
    @security.prices.create!(date: 20.days.ago.to_date, price: 700, currency: "USD")
    @security.prices.create!(date: 10.days.ago.to_date, price: 150, currency: "USD", manual: true)
    failing = FakeProvider.new({})
    failing.stubs(:fetch_security_prices).returns(Provider::Response.new(success?: false, data: nil, error: StandardError.new("timeout")))
    Security.stubs(:provider_for).with("eodhd").returns(failing)

    switch = switch_to("AAPL", "XNAS")

    assert_not switch.save
    assert_equal :no_prices, switch.error
    assert_equal 700, @security.prices.find_by!(date: 20.days.ago.to_date).price.to_i, "the switch rolled back"
    assert_equal "yahoo_finance", @security.reload.price_provider
  end

  test "prices before a capped provider history are kept even when it sends earlier quotes" do
    @security.prices.delete_all
    @security.prices.create!(date: 8.days.ago.to_date, price: 700, currency: "USD")
    @security.prices.create!(date: Date.current, price: 150, currency: "USD", manual: true)
    capped = FakeProvider.new((10.days.ago.to_date..Date.current).index_with { 200 })
    capped.define_singleton_method(:max_history_days) { 5 }
    # Answers with all it has, whatever start it is asked for.
    all_quotes = (10.days.ago.to_date..Date.current).map { |date| OpenStruct.new(date: date, price: 200, currency: "USD") }
    capped.define_singleton_method(:fetch_security_prices) { |**| Provider::Response.new(success?: true, data: all_quotes, error: nil) }
    Security.stubs(:provider_for).with("eodhd").returns(capped)

    switch = switch_to("AAPL", "XNAS")

    assert switch.save, switch.error.inspect
    assert_equal 700, @security.prices.find_by!(date: 8.days.ago.to_date).price.to_i,
      "a date the import does not store keeps its old price"
    assert_equal 150, @security.prices.find_by!(date: Date.current).price.to_i
  end

  test "a provider whose only quote comes just before the requested dates still takes over" do
    # A Saturday window, priced from Friday's close.
    window_start = 3.days.ago.to_date
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new({ 5.days.ago.to_date => 200 }))
    switch = switch_to("AAPL", "XNAS")
    switch.stubs(:price_window_start).returns(window_start)

    assert switch.save, switch.error.inspect
    assert_equal [ 200 ], @security.prices.where(date: window_start..).distinct.pluck(:price).map(&:to_i),
      "the dates are filled from the earlier quote, not the old provider's"
    assert_equal "eodhd", @security.reload.price_provider
  end

  test "an account that takes up the listing before the locks is switched with the rest" do
    switch = switch_to("AAPL.EUFUND", "EUFUND")
    assert_equal [ @account ], switch.moving_accounts

    late = @user.family.accounts.create!(name: "Late account", owner: @user, balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    entry = late.entries.create!(name: "Buy", date: 2.days.ago.to_date, amount: 1000, currency: "USD",
                                 entryable: Trade.new(security: @security, qty: 5, price: 200, currency: "USD"))
    Balance::Materializer.any_instance.stubs(:materialize_balances)

    assert switch.save, switch.error.inspect
    assert_includes switch.moving_accounts, late
    assert_equal "AAPL.EUFUND", entry.entryable.reload.security.ticker
  end

  test "accounts that keep joining while the switch locks are locked again, whole and in order" do
    a, b, c = @account, *2.times.map { |n| extra_account("Joiner #{n}") }
    switch = switch_to("AAPL.EUFUND", "EUFUND")
    # Looked up once to lock and once to check, per attempt: the set grows
    # twice, then holds still on the third attempt.
    switch.stubs(:account_ids_using).with(@security)
          .returns([ a.id ]).then.returns([ a.id, b.id ])
          .then.returns([ a.id, b.id ]).then.returns([ a.id, b.id, c.id ])
          .then.returns([ a.id, b.id, c.id ])
    Balance::Materializer.any_instance.stubs(:materialize_balances)

    assert switch.save, switch.error.inspect
    assert_equal [ a, b, c ].sort_by(&:id), switch.moving_accounts
  end

  test "a switch whose accounts never stop changing rolls back" do
    a, b, c, d = @account, *3.times.map { |n| extra_account("Joiner #{n}") }
    switch = switch_to("AAPL.EUFUND", "EUFUND")
    switch.stubs(:account_ids_using).with(@security)
          .returns([ a.id ]).then.returns([ a.id, b.id ])
          .then.returns([ a.id, b.id ]).then.returns([ a.id, b.id, c.id ])
          .then.returns([ a.id, b.id, c.id ]).then.returns([ a.id, b.id, c.id, d.id ])

    assert_difference -> { DebugLogEntry.count }, 1 do
      assert_raises(RuntimeError) { switch.save }
    end
    assert_not Security.exists?(ticker: "AAPL.EUFUND"), "nothing was kept"
    assert @account.holdings.where(security: @security).exists?
  end

  # The next two write through the raw connection, as another process would:
  # a write through Active Record would clear the query cache they test.
  test "an account that takes up the security after the first lookup is seen past the query cache" do
    late = extra_account("Late account")
    holding = late.holdings.create!(security: securities(:msft), date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    switch = switch_to("AAPL.EUFUND", "EUFUND")
    before_locking(switch) { raw_update(holding, security_id: @security.id) }

    Account.cache do
      assert_equal [ @account ], switch.accounts, "warms the cache"
      assert switch.save, switch.error.inspect
    end

    assert_includes switch.accounts, late
    assert_equal switch.target, holding.reload.security
  end

  test "another family that takes up the security after the first check is seen past the query cache" do
    other = families(:empty).accounts.create!(name: "Other Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    holding = other.holdings.create!(security: securities(:msft), date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    switch = switch_to("AAPL", "XNAS")
    before_locking(switch) { raw_update(holding, security_id: @security.id) }

    Account.cache { assert_not switch.save }

    assert_equal :shared, switch.error
    assert_equal "yahoo_finance", @security.reload.price_provider
    assert_equal [ 999 ], @security.prices.pluck(:price).map(&:to_i)
  end

  test "a target another switch moved to a different feed meanwhile is switched back whole" do
    target = Security.create!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND", name: "Apple fund", price_provider: "eodhd")
    target.prices.create!(date: Date.current, price: 50, currency: "USD")
    holder = extra_account("Fund account")
    holder.holdings.create!(security: target, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")
    switch = switch_to("AAPL.EUFUND", "EUFUND")
    assert_equal [ @account ], switch.accounts, "the target's own feed was not changing"
    before_locking(switch) { raw_update(target, price_provider: "yahoo_finance") }

    assert switch.save, switch.error.inspect

    assert_equal "eodhd", target.reload.price_provider
    assert_equal [ 200 ], target.prices.distinct.pluck(:price).map(&:to_i)
    assert_includes switch.accounts, holder
  end

  test "prices of an offline security with an assigned provider are not taken for hand-entered ones" do
    @security.update!(offline: true, offline_reason: nil)

    assert switch_to("AAPL", "XNAS").save

    assert_equal [ 200 ], @security.prices.distinct.pluck(:price).map(&:to_i)
  end

  test "a new listing takes over the source's splits, and the share count stays" do
    account = extra_account("Split account")
    buy(account, 10, 8.days.ago.to_date)
    @security.splits.create!(ex_date: 5.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")
    materialize(account)
    before = quantities(account, @security)
    assert_equal 20, before.last.last

    switch = switch_to("AAPL.EUFUND", "EUFUND")
    assert switch.save, switch.error.inspect

    assert_equal before, quantities(account, switch.target)
    assert_equal [ [ 5.days.ago.to_date, 2, 1, "manual" ] ],
      switch.target.splits.pluck(:ex_date, :numerator, :denominator, :source)
    assert_equal 1, @security.splits.count, "accounts staying on the old listing still need it"
  end

  test "a listing in use whose splits would change the share count is refused" do
    buy(extra_account("Split account"), 10, 8.days.ago.to_date)
    target = shared_target(price_provider: "eodhd")
    split = @security.splits.create!(ex_date: 5.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")

    switch = switch_to("AAPL.EUFUND", "EUFUND")
    assert_not switch.save
    assert_equal :splits_differ, switch.error
    assert_empty target.splits

    target.splits.create!(ex_date: split.ex_date, numerator: 4, denominator: 2, source: "snaptrade")
    assert switch_to("AAPL.EUFUND", "EUFUND").save, "the same ratio on the same day is the same split"
  end

  test "a split only an unused listing has is refused, unless it came before the position" do
    account = extra_account("Split account")
    buy(account, 10, 8.days.ago.to_date)
    @account.trades.where(security: @security).find_each { |trade| trade.entry.destroy! }
    @account.holdings.where(security: @security).delete_all
    target = Security.create!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND", price_provider: "eodhd")
    split = target.splits.create!(ex_date: 5.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")

    switch = switch_to("AAPL.EUFUND", "EUFUND")
    assert_not switch.save
    assert_equal :splits_differ, switch.error

    split.update!(ex_date: 8.days.ago.to_date)
    assert switch_to("AAPL.EUFUND", "EUFUND").save
    assert_equal 10, quantities(account, target).last.last
  end

  test "a new listing takes over hand-entered closes and the prices from before its history" do
    account = extra_account("Old account")
    buy(account, 1, 30.days.ago.to_date)
    @security.prices.create!(date: 20.days.ago.to_date, price: 700, currency: "USD")
    @security.prices.create!(date: 5.days.ago.to_date, price: 150, currency: "USD", manual: true)
    @security.prices.create!(date: 25.days.ago.to_date, price: 650, currency: "USD", manual: true)

    switch = switch_to("AAPL.EUFUND", "EUFUND")
    assert switch.save, switch.error.inspect

    prices = switch.target.prices.to_h { |price| [ price.date, [ price.price.to_i, price.manual ] ] }
    assert_equal [ 650, true ], prices[25.days.ago.to_date]
    assert_equal [ 700, false ], prices[20.days.ago.to_date]
    assert_equal [ 150, true ], prices[5.days.ago.to_date]
    assert_equal [ 200, false ], prices[3.days.ago.to_date], "the provider's quote replaces the old feed's"
    assert_equal 700, account.holdings.find_by!(security: switch.target, date: 20.days.ago.to_date).price.to_i
    assert_equal 150, account.holdings.find_by!(security: switch.target, date: 5.days.ago.to_date).price.to_i
    assert_equal 4, @security.prices.count, "the old listing keeps its prices"
  end

  test "an unused listing already on the provider takes over hand-entered closes and older prices too" do
    target = Security.create!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND", price_provider: "eodhd")
    (10.days.ago.to_date..Date.current).each { |date| target.prices.create!(date: date, price: 50, currency: "USD") }
    @security.prices.create!(date: 20.days.ago.to_date, price: 700, currency: "USD")
    @security.prices.create!(date: 5.days.ago.to_date, price: 150, currency: "USD", manual: true)

    switch = switch_to("AAPL.EUFUND", "EUFUND")
    assert switch.save, switch.error.inspect

    prices = target.prices.to_h { |price| [ price.date, price.price.to_i ] }
    assert_equal [ 700, 150, 50 ], prices.values_at(20.days.ago.to_date, 5.days.ago.to_date, 3.days.ago.to_date)
  end

  test "a listing in use keeps its own prices, not the source's hand-entered ones" do
    target = shared_target(price_provider: "eodhd")
    @security.prices.create!(date: 5.days.ago.to_date, price: 150, currency: "USD", manual: true)
    @security.prices.create!(date: 20.days.ago.to_date, price: 700, currency: "USD", manual: true)

    assert switch_to("AAPL.EUFUND", "EUFUND").save

    assert_not target.prices.where(manual: true).exists?
    assert_not_includes target.prices.pluck(:price).map(&:to_i), 700
  end

  test "an old stored quote does not stand in for a failed fetch on a listing already on the provider" do
    target = shared_target(price_provider: "eodhd")
    target.prices.update_all(date: 1.year.ago.to_date)
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new({}))

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert_not switch.save
    assert_equal :no_prices, switch.error
    assert @account.holdings.where(security: @security).exists?
  end

  test "a listing already on the provider with a price for every date needs no fetch" do
    target = shared_target(price_provider: "eodhd")
    provider = FakeProvider.new({})
    Security.stubs(:provider_for).with("eodhd").returns(provider)
    days = @account.start_date..Date.current
    target.prices.delete_all
    Security::Price.insert_all!(days.map { |date| { security_id: target.id, date: date, price: 50, currency: "USD" } })

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert switch.save, switch.error.inspect
    assert_empty provider.requests
  end

  test "an untracked security can move to the default provider" do
    Security.stubs(:providers).returns([ @eodhd ])
    Security.stubs(:provider_key_for).with(@eodhd).returns("eodhd")
    @security.update!(price_provider: nil, offline: true, offline_reason: nil)
    assert_nil @security.pricing_provider_key

    switch = switch_to("AAPL", "XNAS")

    assert switch.save, switch.error.inspect
    assert_equal "eodhd", @security.reload.price_provider
    assert_not @security.offline?
  end

  test "the balances a provider reports go back over the rebuilt ones" do
    restored = []
    Account::Syncer.any_instance.stubs(:apply_provider_balance_overrides).with { restored << :balances }

    switch = switch_to("AAPL", "XNAS")

    assert switch.save, switch.error.inspect
    assert_equal switch.accounts.size, restored.size
  end

  test "cash is refused on either side of the switch" do
    cash = Security.cash_for(@account)

    from_cash = Security::ProviderSwitch.new(cash, ticker: "AAPL", exchange_operating_mic: "XNAS", provider: "eodhd", user: @user)
    assert_not from_cash.save
    assert_equal :cash, from_cash.error

    to_cash = switch_to(cash.ticker, nil)
    assert_not to_cash.save
    assert_equal :cash, to_cash.error
    assert cash.reload.offline?
  end

  private
    # Runs the block between the switch's first checks and its locks.
    def before_locking(switch, &block)
      switch.define_singleton_method(:apply!) do
        block.call
        super()
      end
    end

    def raw_update(record, attributes)
      column, value = attributes.first
      Account.connection.raw_connection.exec_params(
        "UPDATE #{record.class.table_name} SET #{column} = $1 WHERE id = $2", [ value, record.id ]
      )
    end

    # A listing another family holds, with one stored close.
    def shared_target(price_provider:)
      target = Security.create!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND", name: "Apple fund", price_provider: price_provider)
      target.prices.create!(date: 3.days.ago.to_date, price: 50, currency: "USD")
      other = families(:empty).accounts.create!(name: "Other Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
      other.holdings.create!(security: target, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")
      target
    end

    def buy(account, qty, date)
      account.entries.create!(name: "Buy", date: date, amount: qty * 100, currency: "USD",
                              entryable: Trade.new(security: @security, qty: qty, price: 100, currency: "USD", investment_activity_label: "Buy"))
    end

    def materialize(account)
      Balance::Materializer.new(account, strategy: :forward).materialize_balances
    end

    # [date, units] of each day the account holds the security.
    def quantities(account, security)
      account.holdings.where(security: security).order(:date).pluck(:date, :qty).map { |date, qty| [ date, qty.to_i ] }
    end

    def extra_account(name)
      @user.family.accounts.create!(name: name, owner: @user, balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    end

    def switch_to(ticker, mic, provider: "eodhd")
      Security::ProviderSwitch.new(@security, ticker: ticker, exchange_operating_mic: mic, provider: provider, user: @user)
    end
end
