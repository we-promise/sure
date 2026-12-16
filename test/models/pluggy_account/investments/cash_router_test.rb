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

  test "a pair Sure's matching suggested within the connection is confirmed when Pluggy files the bank side under investments" do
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

  test "a bank transaction of the same amount that Pluggy does not file under investments is only suggested" do
    pix = bank_transaction(@checking, 500, "2026-01-17", "Pix enviado - Maria", category_id: "05070000")
    interest = bank_transaction(@checking, -80, "2026-01-15", "Rendimentos", category_id: "03060000")
    movements(
      movement("buy-1", "BUY", date: "2026-01-14", amount: 500, net: 500),
      movement("sell-1", "SELL", date: "2026-01-15", amount: 80, net: 80).merge("investmentId" => "inv-lci")
    )

    2.times { process }

    [ [ "buy-1:in", pix ], [ "sell-1:out", interest ] ].each do |external_id, bank_entry|
      transfer = cash(external_id).entryable.reload.transfer
      assert transfer.pending?, "#{external_id} waits for the user"
      assert_includes [ transfer.inflow_transaction, transfer.outflow_transaction ], bank_entry.entryable
    end
    assert_nil pix.entryable.reload.kind.presence_in(%w[funds_movement investment_contribution]), "the Pix still counts as spending"

    cash("buy-1:in").entryable.transfer.reject!
    process
    assert_nil pix.entryable.reload.transfer, "a suggestion the user rejected is not made again"
  end

  test "a day is not combined over a contribution the user annotated or put in a transfer of their own" do
    other_bank = @family.accounts.create!(name: "Outro banco", balance: 0, currency: "BRL", accountable: Depository.new)
    movements(
      movement("buy-1", "BUY", date: "2026-01-14", amount: 100, net: 100),
      movement("buy-2", "BUY", date: "2026-01-14", amount: 200, net: 200).merge("investmentId" => "inv-lci"),
      movement("buy-3", "BUY", date: "2026-02-14", amount: 100, net: 100),
      movement("buy-4", "BUY", date: "2026-02-14", amount: 200, net: 200).merge("investmentId" => "inv-lci")
    )
    process
    cash("buy-1:in").update!(notes: "paid from my other bank")
    outside = bank_transaction(other_bank, 100, "2026-02-14", "TED")
    Transfer.create!(inflow_transaction: cash("buy-3:in").entryable, outflow_transaction: outside.entryable, status: "confirmed")
    january = bank_transaction(@checking, 300, "2026-01-15", "Aplicação")
    february = bank_transaction(@checking, 300, "2026-02-15", "Aplicação")

    process

    assert_equal "paid from my other bank", cash("buy-1:in").notes
    assert_equal outside.entryable, cash("buy-3:in").entryable.reload.transfer.outflow_transaction
    assert_nil january.entryable.reload.transfer
    assert_nil february.entryable.reload.transfer
    assert_equal 0, @account.entries.sum(:amount)
  end

  test "trades booked one by one are replaced, not doubled, when their day is later paid as one amount" do
    movements(
      movement("buy-1", "BUY", date: "2026-01-14", amount: 100, net: 100),
      movement("buy-2", "BUY", date: "2026-01-14", amount: 200, net: 200).merge("investmentId" => "inv-lci")
    )
    process
    assert_equal [ -100, -200 ], [ cash("buy-1:in").amount, cash("buy-2:in").amount ]
    application = bank_transaction(@checking, 300, "2026-01-15", "Aplicação")

    process

    assert_nil cash("buy-1:in")
    assert_nil cash("buy-2:in")
    assert_linked cash("day_2026-01-14_BRL:in"), application
    assert_equal 0, @account.entries.sum(:amount), "the cash is booked once"
  end

  test "a day linked to its bank transaction stays linked when a look-alike of one of its trades shows up" do
    credit = bank_transaction(@checking, -3000, "2026-11-01", "Resgate RDB")
    movements(
      movement("sell-1", "SELL", date: "2026-11-01", amount: 1000, net: 1000),
      movement("sell-2", "SELL", date: "2026-11-01", amount: 2000, net: 2000).merge("investmentId" => "inv-lci")
    )
    process
    look_alike = bank_transaction(@checking, -1000, "2026-11-03", "Pix recebido", category_id: "05070000")

    process

    assert_linked cash("day_2026-11-01_BRL:out"), credit
    assert_nil look_alike.entryable.reload.transfer
    assert_nil cash("sell-1:out")
  end

  test "a purchase and a redemption on one day are never settled as their difference" do
    unrelated = bank_transaction(@checking, 200, "2026-01-15", "Aplicação")
    movements(
      movement("buy-1", "BUY", date: "2026-01-14", amount: 300, net: 300),
      movement("sell-1", "SELL", date: "2026-01-14", amount: 100, net: 100).merge("investmentId" => "inv-lci")
    )

    process

    assert_nil unrelated.entryable.reload.transfer
    assert_equal [ -300, 100 ], [ cash("buy-1:in").amount, cash("sell-1:out").amount ]
  end

  test "only the connection's bank accounts in the trade's currency are searched" do
    card = @family.accounts.create!(name: "Cartão", balance: 0, currency: "BRL", accountable: CreditCard.new)
    AccountProvider.create!(account: card, provider: @pluggy_item.pluggy_accounts.create!(account_id: "acc-card", name: "Cartão", account_type: "CREDIT", currency: "BRL"))
    dollars = @family.accounts.create!(name: "Conta global", balance: 0, currency: "USD", accountable: Depository.new)
    AccountProvider.create!(account: dollars, provider: @pluggy_item.pluggy_accounts.create!(account_id: "acc-usd", name: "Conta global", account_type: "BANK", currency: "USD"))
    on_card = bank_transaction(card, 1000, "2026-01-14", "Aplicação")
    in_dollars = bank_transaction(dollars, 1000, "2026-01-14", "Aplicação", currency: "BRL")
    movements(movement("buy-1", "BUY", date: "2026-01-14", amount: 1000, net: 1000))

    process

    assert_nil cash("buy-1:in").entryable.transfer
    assert_nil on_card.entryable.reload.transfer
    assert_nil in_dollars.entryable.reload.transfer
  end

  test "a linked contribution is booked in whole cents, as its bank side is" do
    application = bank_transaction(@checking, 1000.13, "2026-01-14", "Aplicação")
    movements(movement("buy-1", "BUY", date: "2026-01-14", amount: 1000.126, net: 1000.126))

    process

    assert_equal BigDecimal("-1000.13"), cash("buy-1:in").amount
    assert_linked cash("buy-1:in"), application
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

    # Filed by Pluggy under investments (03) unless another category is given.
    def bank_transaction(account, amount, date, name, category_id: "03000000", currency: "BRL")
      extra = category_id ? { "pluggy" => { "category_id" => category_id } } : {}
      account.entries.create!(name: name, date: Date.iso8601(date), amount: amount, currency: currency, entryable: Transaction.new(extra: extra))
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
