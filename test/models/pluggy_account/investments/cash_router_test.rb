require "test_helper"

class PluggyAccount::Investments::CashRouterTest < ActiveSupport::TestCase
  setup do
    @pluggy_item = pluggy_items(:one)
    @family = @pluggy_item.family
    @container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL")
    @account = @family.accounts.create!(name: "Nubank · Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: @account, provider: @container)
    @checking = bank_account("acc-bank", "Nubank · Conta")
    @container.update!(raw_holdings_payload: [
      { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL" },
      { "id" => "inv-lci", "name" => "LCI Banco", "type" => "FIXED_INCOME", "subtype" => "LCI", "currencyCode" => "BRL" }
    ])
  end

  test "a purchase's cash is linked to the application in the connection's bank account as a confirmed transfer" do
    application = bank_transaction(@checking, 1000, "2026-01-15", "Aplicação RDB")
    movements(movement("buy-1", "BUY", date: "2026-01-14", amount: 1000, net: 1000))

    process

    contribution = cash("buy-1:in")
    assert_equal [ BigDecimal("-1000"), "CDB Banco", "Contribution" ],
                 [ contribution.amount, contribution.name, contribution.entryable.investment_activity_label ]
    assert_linked contribution, application
    assert_equal "investment_contribution", application.entryable.reload.kind
    assert_equal 0, @account.entries.sum(:amount), "the account's cash nets to zero"
  end

  test "a redemption's cash is linked to the bank's credit, and running again keeps the pair" do
    credit = bank_transaction(@checking, -1080, "2026-07-22", "Resgate RDB")
    movements(movement("sell-1", "SELL", date: "2026-07-22", amount: 1100, net: 1080))

    assert_difference "Transfer.count", 1 do
      2.times { process }
    end

    assert_linked cash("sell-1:out"), credit
  end

  test "two redemptions the bank pays as one credit get one withdrawal, linked to it" do
    credit = bank_transaction(@checking, -3000, "2026-11-01", "Resgate RDB")
    movements(
      movement("sell-1", "SELL", date: "2026-11-01", amount: 1000, net: 1000),
      movement("sell-2", "SELL", date: "2026-11-01", amount: 2000, net: 2000).merge("investmentId" => "inv-lci")
    )

    process

    assert_nil cash("sell-1:out")
    assert_nil cash("sell-2:out")
    day = cash("day_2026-11-01_BRL:out")
    assert_equal [ BigDecimal("3000"), "CDB Banco + LCI Banco", "funds_movement" ], [ day.amount, day.name, day.entryable.kind ]
    assert_linked day, credit
    assert_equal 0, @account.entries.sum(:amount)
  end

  test "a day paid as one amount goes back to one entry per trade when the bank's credit goes away" do
    credit = bank_transaction(@checking, -3000, "2026-11-01", "Resgate RDB")
    movements(
      movement("sell-1", "SELL", date: "2026-11-01", amount: 1000, net: 1000),
      movement("sell-2", "SELL", date: "2026-11-01", amount: 2000, net: 2000).merge("investmentId" => "inv-lci")
    )
    process
    credit.destroy!

    process

    assert_nil cash("day_2026-11-01_BRL:out")
    assert_equal [ 1000, 2000 ], [ cash("sell-1:out").amount, cash("sell-2:out").amount ]
    assert_nil cash("sell-1:out").entryable.transfer
  end

  test "a purchase with no bank side in the connection keeps its contribution, for Sure's matching to suggest" do
    other_bank = @family.accounts.create!(name: "Itaú · Conta", balance: 0, currency: "BRL", accountable: Depository.new)
    payment = bank_transaction(other_bank, 1000, "2026-01-14", "Pix enviado")
    movements(movement("buy-1", "BUY", date: "2026-01-14", amount: 1000, net: 1000))

    process

    contribution = cash("buy-1:in")
    assert_nil contribution.entryable.transfer, "another connection's account is not searched"
    assert_difference "Transfer.count", 1 do
      @family.auto_match_transfers!
    end
    transfer = contribution.entryable.reload.transfer
    assert transfer.pending?, "a suggestion, as for any provider"
    assert_equal payment.entryable, transfer.outflow_transaction
  end

  test "a pair Sure's matching suggested within the connection is confirmed" do
    application = bank_transaction(@checking, 1000, "2026-01-14", "Aplicação RDB")
    movements(movement("buy-1", "BUY", date: "2026-01-14", amount: 1000, net: 1000))
    PluggyAccount::Investments::CashRouter.any_instance.stubs(:settlement_targets).returns([])
    process
    @family.auto_match_transfers!
    assert cash("buy-1:in").entryable.transfer.pending?
    PluggyAccount::Investments::CashRouter.any_instance.unstub(:settlement_targets)

    process

    assert_linked cash("buy-1:in"), application
  end

  test "a pair the user unlinked stays unlinked" do
    application = bank_transaction(@checking, 1000, "2026-01-14", "Aplicação RDB")
    movements(movement("buy-1", "BUY", date: "2026-01-14", amount: 1000, net: 1000))
    process
    cash("buy-1:in").entryable.transfer.reject!

    process

    assert_nil cash("buy-1:in").entryable.reload.transfer
    assert_nil application.entryable.reload.transfer
  end

  test "a bank transaction outside the settlement window, of another amount or already in a transfer is not taken" do
    bank_transaction(@checking, 1000, "2026-01-20", "Aplicação RDB")
    bank_transaction(@checking, 1000.01, "2026-01-14", "Aplicação RDB")
    savings = bank_account("acc-savings", "Nubank · Poupança")
    taken = bank_transaction(@checking, 1000, "2026-01-14", "Transferência")
    other_side = bank_transaction(savings, -1000, "2026-01-14", "Transferência")
    Transfer.create!(inflow_transaction: other_side.entryable, outflow_transaction: taken.entryable, status: "confirmed")
    movements(movement("buy-1", "BUY", date: "2026-01-14", amount: 1000, net: 1000))

    process

    assert_nil cash("buy-1:in").entryable.transfer
  end

  test "a connection with no bank account books the cash and links nothing" do
    @checking.account_providers.destroy_all
    bank_transaction(@checking, 1000, "2026-01-14", "Aplicação RDB")
    movements(movement("buy-1", "BUY", date: "2026-01-14", amount: 1000, net: 1000))

    assert_no_difference "Transfer.count" do
      process
    end
    assert_equal(-1000, cash("buy-1:in").amount)
  end

  private

    def process
      activities = PluggyAccount::Investments::ActivitiesProcessor.new(@container)
      activities.process
      PluggyAccount::Investments::CashRouter.new(@container, activities.movements).route
    end

    def movements(*rows)
      @container.update!(raw_activities_payload: rows)
    end

    def movement(id, type, date:, amount:, net:)
      { "id" => id, "investmentId" => "inv-cdb", "type" => type, "date" => "#{date}T00:00:00.000Z", "amount" => amount, "netAmount" => net }
    end

    def bank_account(account_id, name)
      account = @family.accounts.create!(name: name, balance: 0, currency: "BRL", accountable: Depository.new)
      AccountProvider.create!(account: account, provider: @pluggy_item.pluggy_accounts.create!(account_id: account_id, name: name, account_type: "BANK", currency: "BRL"))
      account
    end

    def bank_transaction(account, amount, date, name)
      account.entries.create!(name: name, date: Date.iso8601(date), amount: amount, currency: "BRL", entryable: Transaction.new)
    end

    def cash(external_id)
      @account.entries.find_by(external_id: external_id, source: "pluggy", entryable_type: "Transaction")
    end

    def assert_linked(leg, bank_entry)
      transfer = leg.entryable.reload.transfer
      assert transfer, "#{leg.external_id} is in no transfer"
      assert transfer.confirmed?
      assert_includes [ transfer.inflow_transaction, transfer.outflow_transaction ], bank_entry.entryable
    end
end
