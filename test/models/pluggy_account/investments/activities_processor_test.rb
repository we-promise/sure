require "test_helper"

class PluggyAccount::Investments::ActivitiesProcessorTest < ActiveSupport::TestCase
  setup do
    @pluggy_item = pluggy_items(:one)
    @family = @pluggy_item.family
    @container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL")
    @account = @family.accounts.create!(name: "Nubank · Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: @account, provider: @container)
    @container.update!(raw_holdings_payload: [
      { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "quantity" => 0, "value" => 1.1 }
    ])
  end

  test "a purchase and a redemption become trades whose cash comes in and goes out" do
    @container.update!(raw_activities_payload: [
      movement("buy-1", "BUY", date: "2026-01-14", quantity: 1000, value: 1.0, amount: 1000, net: 1000),
      movement("sell-1", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080, expenses: { "incomeTax" => 18, "iof" => 2 })
    ])

    process

    buy = trade_entry("buy-1")
    assert_equal 1000, buy.trade.qty
    assert_equal 1, buy.trade.price
    assert_equal 1000, buy.amount
    assert_equal "Buy", buy.trade.investment_activity_label
    assert_equal "CDB Banco", buy.name
    assert_equal "PLUGGY:INV-CDB:#{@container.pluggy_item_id.delete("-").first(12).upcase}", buy.trade.security.ticker
    assert buy.trade.security.offline?, "fixed income has no market quote to fetch"

    sell = trade_entry("sell-1")
    assert_equal(-1000, sell.trade.qty)
    assert_equal(-1080, sell.amount, "a redemption books what reached the holder")
    assert_equal 20, sell.trade.fee, "the income tax and IOF withheld are the trade's fee"

    assert_equal [ -1000, 1080 ], cash_entries.map(&:amount)
    assert_equal %w[Contribution Withdrawal], cash_entries.map { |entry| entry.transaction.investment_activity_label }
    assert_equal %w[investment_contribution funds_movement], cash_entries.map { |entry| entry.transaction.kind },
                 "a contribution as any provider's; a redemption, which always goes to an account, never as spending"
    assert_equal 0, @account.entries.sum(:amount), "the account's cash nets to zero"
  end

  test "a movement without units is counted in the position's units, at its own or the position's unit price" do
    @container.update!(raw_activities_payload: [
      movement("buy-1", "BUY", date: "2026-01-14", value: 1.0, amount: 1000, net: 1000),
      movement("amort-1", "AMORTIZATION", date: "2026-03-01", amount: 55, net: 55)
    ])

    process

    assert_equal [ 1000, 1 ], [ trade_entry("buy-1").trade.qty, trade_entry("buy-1").trade.price ]
    amortization = trade_entry("amort-1").trade
    assert_equal [ -50, BigDecimal("1.1") ], [ amortization.qty, amortization.price ], "55 at the 1.10 a unit is worth now, not one unit at 55"
  end

  test "a redemption corrected to withhold nothing clears the fee it had" do
    @container.update!(raw_activities_payload: [ movement("sell-1", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    process
    assert_equal 20, trade_entry("sell-1").trade.fee

    @container.update!(raw_activities_payload: [ movement("sell-1", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1100) ])
    process
    assert_equal 0, trade_entry("sell-1").trade.fee
  end

  test "a purchase whose trade fails leaves no contribution behind" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-01-14", quantity: 1000, value: 1.0, amount: 1000, net: 1000) ])
    Account::ProviderImportAdapter.any_instance.stubs(:import_trade).raises(ActiveRecord::RecordInvalid)

    counts = process

    assert_equal 1, counts[:failed]
    assert_empty cash_entries
  end

  test "interest, tax and transfers are not imported" do
    @container.update!(raw_activities_payload: [
      movement("int-1", "INTEREST", date: "2026-07-01", quantity: 0.5, value: 20, amount: 10, net: 10),
      movement("tax-1", "TAX", date: "2026-07-01", amount: 3, net: 3),
      movement("trf-1", "TRANSFER", date: "2026-07-01", amount: 5, net: 5)
    ])

    result = process

    assert_equal({ trades: 0, skipped: 3, failed: 0 }, result)
    assert_empty @account.entries.where(entryable_type: %w[Trade Transaction])
  end

  test "a purchase whose money leaves the position is not imported" do
    coupon = movement("coupon-1", "BUY", date: "2026-01-02", quantity: 2.73, value: 100, amount: 273, net: 273).merge("movementType" => "DEBIT")
    @container.update!(raw_activities_payload: [ coupon ])

    result = process

    assert_equal({ trades: 0, skipped: 1, failed: 0 }, result)
    assert_empty @account.entries.where(entryable_type: %w[Trade Transaction])
  end

  test "a movement keeps the calendar date Pluggy sends, whatever the time zone" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-02-18", quantity: 10, value: 1.0, amount: 10, net: 10) ])

    Time.use_zone("America/Sao_Paulo") { process }

    assert_equal [ Date.new(2026, 2, 18) ], @account.entries.distinct.pluck(:date)
  end

  test "a movement with a time of day falls on the family's local day" do
    late = movement("buy-1", "BUY", date: "2026-02-18", quantity: 10, value: 1.0, amount: 10, net: 10).merge("date" => "2026-02-19T02:00:00.000Z")
    @container.update!(raw_activities_payload: [ late ])

    Time.use_zone("America/Sao_Paulo") { process }

    assert_equal [ Date.new(2026, 2, 18) ], @account.entries.distinct.pluck(:date)
  end

  test "processing the same movements again changes nothing" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-01-14", quantity: 10, value: 1.0, amount: 10, net: 10) ])

    2.times { process }

    assert_equal 2, @account.entries.count
  end

  test "a movement of an investment Pluggy no longer lists, or without its investment, is skipped" do
    @container.update!(raw_activities_payload: [
      movement("gone-1", "BUY", date: "2026-01-14", amount: 10, net: 10).merge("investmentId" => "inv-gone"),
      movement("untagged-1", "BUY", date: "2026-01-14", amount: 10, net: 10).except("investmentId")
    ])

    assert_no_difference "Entry.count" do
      process
    end
  end

  private

    # The movements become trades, and the router books the cash they moved.
    def process
      activities = PluggyAccount::Investments::ActivitiesProcessor.new(@container)
      counts = activities.process
      PluggyAccount::Investments::CashRouter.new(@container, activities.movements).route
      counts
    end

    def movement(id, type, date:, amount:, net:, quantity: nil, value: nil, expenses: nil)
      { "id" => id, "investmentId" => "inv-cdb", "type" => type, "date" => "#{date}T00:00:00.000Z", "tradeDate" => "#{date}T00:00:00.000Z",
        "quantity" => quantity, "value" => value, "amount" => amount, "netAmount" => net, "expenses" => expenses }
    end

    def trade_entry(external_id)
      @account.entries.find_by!(external_id: external_id, source: "pluggy", entryable_type: "Trade")
    end

    def cash_entries
      @account.entries.where(entryable_type: "Transaction").order(:date, :external_id).to_a
    end
end
