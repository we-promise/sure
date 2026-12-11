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

    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    buy = trade_entry("buy-1")
    assert_equal 1000, buy.trade.qty
    assert_equal 1, buy.trade.price
    assert_equal 1000, buy.amount
    assert_equal "Buy", buy.trade.investment_activity_label
    assert_equal "CDB Banco", buy.name
    assert_equal "inv-cdb", buy.trade.security.ticker.downcase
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

  test "a redemption corrected to withhold nothing clears the fee it had" do
    @container.update!(raw_activities_payload: [ movement("sell-1", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    assert_equal 20, trade_entry("sell-1").trade.fee

    @container.update!(raw_activities_payload: [ movement("sell-1", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1100) ])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    assert_equal 0, trade_entry("sell-1").trade.fee
  end

  test "a purchase whose trade fails leaves no contribution behind" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-01-14", quantity: 1000, value: 1.0, amount: 1000, net: 1000) ])
    Account::ProviderImportAdapter.any_instance.stubs(:import_trade).raises(ActiveRecord::RecordInvalid)

    counts = PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_equal 1, counts[:failed]
    assert_empty cash_entries
  end

  test "interest, tax and transfers are not imported" do
    @container.update!(raw_activities_payload: [
      movement("int-1", "INTEREST", date: "2026-07-01", quantity: 0.5, value: 20, amount: 10, net: 10),
      movement("tax-1", "TAX", date: "2026-07-01", amount: 3, net: 3),
      movement("trf-1", "TRANSFER", date: "2026-07-01", amount: 5, net: 5)
    ])

    result = PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_equal({ trades: 0, skipped: 3, failed: 0 }, result)
    assert_empty @account.entries.where(entryable_type: %w[Trade Transaction])
  end

  test "a purchase whose money leaves the position is not imported" do
    coupon = movement("coupon-1", "BUY", date: "2026-01-02", quantity: 2.73, value: 100, amount: 273, net: 273).merge("movementType" => "DEBIT")
    @container.update!(raw_activities_payload: [ coupon ])

    result = PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_equal({ trades: 0, skipped: 1, failed: 0 }, result)
    assert_empty @account.entries.where(entryable_type: %w[Trade Transaction])
  end

  test "a movement keeps the calendar date Pluggy sends, whatever the time zone" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-02-18", quantity: 10, value: 1.0, amount: 10, net: 10) ])

    Time.use_zone("America/Sao_Paulo") { PluggyAccount::Investments::ActivitiesProcessor.new(@container).process }

    assert_equal [ Date.new(2026, 2, 18) ], @account.entries.distinct.pluck(:date)
  end

  test "a movement with a time of day falls on the family's local day" do
    late = movement("buy-1", "BUY", date: "2026-02-18", quantity: 10, value: 1.0, amount: 10, net: 10).merge("date" => "2026-02-19T02:00:00.000Z")
    @container.update!(raw_activities_payload: [ late ])

    Time.use_zone("America/Sao_Paulo") { PluggyAccount::Investments::ActivitiesProcessor.new(@container).process }

    assert_equal [ Date.new(2026, 2, 18) ], @account.entries.distinct.pluck(:date)
  end

  test "processing the same movements again changes nothing" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-01-14", quantity: 10, value: 1.0, amount: 10, net: 10) ])

    2.times { PluggyAccount::Investments::ActivitiesProcessor.new(@container).process }

    assert_equal 2, @account.entries.count
  end

  test "a movement of an investment Pluggy no longer lists, or without its investment, is skipped" do
    @container.update!(raw_activities_payload: [
      movement("gone-1", "BUY", date: "2026-01-14", amount: 10, net: 10).merge("investmentId" => "inv-gone"),
      movement("untagged-1", "BUY", date: "2026-01-14", amount: 10, net: 10).except("investmentId")
    ])

    assert_no_difference "Entry.count" do
      PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    end
  end

  test "automatic matching pairs a purchase with the bank account's side, like any provider's deposit" do
    checking = @family.accounts.create!(name: "Nubank · Conta", balance: 0, currency: "BRL", accountable: Depository.new)
    bank_account = @pluggy_item.pluggy_accounts.create!(account_id: "acc-bank", name: "Conta", account_type: "BANK", currency: "BRL")
    AccountProvider.create!(account: checking, provider: bank_account)
    application = checking.entries.create!(name: "Aplicação em CDB", date: Date.new(2026, 1, 14), amount: 1000, currency: "BRL",
                                           entryable: Transaction.new(kind: "funds_movement"))
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-01-14", quantity: 1000, value: 1.0, amount: 1000, net: 1000) ])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_difference "Transfer.count", 1 do
      @family.auto_match_transfers!
    end
    transfer = Transfer.order(:created_at).last
    assert transfer.pending?, "a suggestion, as for any provider"
    assert_equal "funds_movement", application.transaction.reload.kind, "nothing moves until it is confirmed"

    transfer.confirm!
    assert_equal "investment_contribution", application.transaction.reload.kind
  end

  test "a fixed-income title reapplied the same day books its two trades and no cash" do
    reapplication_payload
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_equal(-1080, trade_entry("sell-old").amount)
    new_buy = trade_entry("buy-new")
    assert_equal 1080, new_buy.amount
    assert_equal "Reinvestment", new_buy.trade.investment_activity_label
    assert_empty cash_entries, "no money left the bank"
    assert_equal 0, @account.entries.sum(:amount)
  end

  test "a reapplication removes the cash an earlier sync booked for its sides, unless the user worked on it" do
    @container.update!(raw_activities_payload: [ movement("sell-old", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    assert_equal [ "sell-old:out" ], cash_entries.map(&:external_id)

    reapplication_payload
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    assert_empty cash_entries

    @container.update!(raw_activities_payload: [ movement("sell-old", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    cash_entries.first.update!(notes: "resgate do CDB")

    reapplication_payload
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    assert_equal %w[buy-new:in sell-old:out], cash_entries.map(&:external_id).sort, "the user's note keeps the pair's cash, both sides"
    assert_equal "Buy", trade_entry("buy-new").trade.investment_activity_label
    assert_equal 0, @account.entries.sum(:amount), "no side is left alone"
  end

  test "a category the user locked on one side's cash keeps both sides' cash" do
    @container.update!(raw_activities_payload: [ movement("sell-old", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    withdrawal = cash_entries.sole
    withdrawal.transaction.update!(category: categories(:income))
    withdrawal.transaction.lock_attr!(:category_id)

    reapplication_payload
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_equal %w[buy-new:in sell-old:out], cash_entries.map(&:external_id).sort
    assert_equal 0, @account.entries.sum(:amount)
  end

  test "two applications that could each be the reapplication pair with neither" do
    reapplication_payload(extra_buy: true)
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_equal %w[buy-new:in buy-twin:in sell-old:out], cash_entries.map(&:external_id).sort
    assert_equal "Buy", trade_entry("buy-new").trade.investment_activity_label
  end

  test "a redemption that leaves the position open is no reapplication" do
    reapplication_payload
    @container.update!(raw_holdings_payload: @container.raw_holdings_payload.map { |inv| inv["id"] == "inv-cdb" ? inv.merge("quantity" => 500, "balance" => 550, "status" => "ACTIVE") : inv })
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_equal %w[buy-new:in sell-old:out], cash_entries.map(&:external_id).sort
  end

  test "a fixed-income position Pluggy sends no purchase for gets one on the day and for the amount it reports" do
    bought_without_history
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    buy = trade_entry("synthetic-inv-cdb")
    assert_equal Date.new(2025, 11, 3), buy.date
    assert_equal 5000, buy.trade.qty
    assert_equal 10, buy.trade.price
    assert_equal 50000, buy.amount
    assert buy.trade.extra.dig("pluggy", "synthetic")
    contribution = cash_entries.sole
    assert_equal "synthetic-inv-cdb:in", contribution.external_id
    assert_equal(-50000, contribution.amount)
    assert contribution.transaction.extra.dig("pluggy", "synthetic")
    assert_equal 0, @account.entries.sum(:amount)

    assert_no_difference "Entry.count" do
      PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    end
  end

  test "no purchase is made up from an incomplete snapshot, beside Pluggy's own trades, or for a position with a redemption" do
    bought_without_history
    @container.update!(activities_fetch_pending: false)
    assert_no_difference("Entry.count") { PluggyAccount::Investments::ActivitiesProcessor.new(@container).process }

    @container.update!(activities_fetch_pending: true, raw_activities_payload: [ movement("sell-1", "SELL", date: "2026-07-22", quantity: 10, value: 11, amount: 110, net: 110) ])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    assert_nil @account.entries.find_by(external_id: "synthetic-inv-cdb")

    @container.update!(raw_activities_payload: [])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    assert_nil @account.entries.find_by(external_id: "synthetic-inv-cdb"), "Pluggy's SELL trade from an earlier sync is enough"
  end

  test "the first real purchase takes the synthetic one's place, keeping its entries" do
    bought_without_history
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    trade_id = trade_entry("synthetic-inv-cdb").id
    cash_id = cash_entries.sole.id

    @container.update!(raw_activities_payload: [
      movement("buy-2", "BUY", date: "2026-01-10", quantity: 100, value: 10.5, amount: 1050, net: 1050),
      movement("buy-1", "BUY", date: "2025-11-03", quantity: 5000, value: 10, amount: 50000, net: 50000)
    ])
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process

    assert_equal trade_id, trade_entry("buy-1").id
    assert_equal cash_id, @account.entries.find_by!(external_id: "buy-1:in").id
    assert_empty @account.entries.where("external_id LIKE 'synthetic-%'")
    assert_equal [ -50000, -1050 ], cash_entries.map(&:amount)
  end

  test "a synthetic contribution already in a transfer keeps its amount when the real purchase differs" do
    bought_without_history
    PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    checking = @family.accounts.create!(name: "Conta", balance: 0, currency: "BRL", accountable: Depository.new)
    outflow = checking.entries.create!(name: "Aplicação", date: Date.new(2025, 11, 3), amount: 50000, currency: "BRL", entryable: Transaction.new)
    Transfer.create!(inflow_transaction: cash_entries.sole.transaction, outflow_transaction: outflow.transaction, status: "confirmed")

    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2025-11-03", quantity: 5000, value: 10.01, amount: 50050, net: 50050) ])
    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
      PluggyAccount::Investments::ActivitiesProcessor.new(@container).process
    end

    assert_equal(-50000, @account.entries.find_by!(external_id: "buy-1:in").amount)
    assert_equal 50050, trade_entry("buy-1").amount
  end

  private
    def bought_without_history
      @container.update!(activities_fetch_pending: true, raw_activities_payload: [], raw_holdings_payload: [
        { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "status" => "ACTIVE",
          "quantity" => 5000, "value" => 11, "balance" => 55000, "amountOriginal" => 50000, "purchaseDate" => "2025-11-03T03:00:00.000Z" }
      ])
    end

    # inv-cdb (emptied) matures on 2026-07-22 and pays 1080 out; inv-new is
    # bought for the same 1080 that day.
    def reapplication_payload(extra_buy: false)
      @container.update!(raw_holdings_payload: [
        { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "quantity" => 0, "balance" => 0, "status" => "TOTAL_WITHDRAWAL" },
        { "id" => "inv-new", "name" => "CDB Banco 2", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "quantity" => 1080, "balance" => 1085, "status" => "ACTIVE" },
        { "id" => "inv-twin", "name" => "CDB Banco 3", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "quantity" => 1080, "balance" => 1085, "status" => "ACTIVE" }
      ])
      rows = [
        movement("sell-old", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080),
        movement("buy-new", "BUY", date: "2026-07-22", quantity: 1080, value: 1.0, amount: 1080, net: 1080).merge("investmentId" => "inv-new")
      ]
      rows << movement("buy-twin", "BUY", date: "2026-07-22", quantity: 1080, value: 1.0, amount: 1080.01, net: 1080.01).merge("investmentId" => "inv-twin") if extra_buy
      @container.update!(raw_activities_payload: rows)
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
