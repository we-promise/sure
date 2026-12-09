require "test_helper"

class PluggyAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  test "parse_transaction_amount negates bank account amounts" do
    p = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    assert_equal(-100, p.send(:parse_transaction_amount, { "amount" => 100 }))
    assert_equal(50, p.send(:parse_transaction_amount, { "amount" => -50 }))
  end

  # Pluggy signs card transactions from the card ledger's side: a purchase is
  # positive and a bill payment or refund negative, which is already Sure's
  # positive-is-money-out convention.
  test "parse_transaction_amount keeps credit card amounts as Pluggy signs them" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    p = PluggyAccount::Transactions::Processor.new(card)
    assert_equal(75, p.send(:parse_transaction_amount, { "amount" => 75, "type" => "DEBIT" }))
    assert_equal(-150, p.send(:parse_transaction_amount, { "amount" => -150, "type" => "CREDIT" }))
  end

  test "build_extra_metadata flags pending from status" do
    p = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    pending = p.send(:build_extra_metadata, { "id" => "t1", "status" => "PENDING", "merchant" => "M", "category" => "C" })
    assert pending["pluggy"]["pending"]
    posted = p.send(:build_extra_metadata, { "id" => "t2", "status" => "POSTED" })
    refute posted["pluggy"]["pending"]
  end

  test "process imports each transaction with negated amount" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts; true }
    fake_account = OpenStruct.new(currency: "BRL", id: 1)

    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(fake_account)
    acct.stubs(:raw_transactions_payload).returns([
      { "id" => "t1", "amount" => 100, "status" => "POSTED", "date" => "2026-01-01", "currencyCode" => "BRL", "description" => "Coffee" }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    result = PluggyAccount::Transactions::Processor.new(acct).process
    assert_equal 1, recorded.size
    assert_equal(-100, recorded.first[:amount])
    assert_equal "pluggy", recorded.first[:source]
    assert_equal "t1", recorded.first[:external_id]
  end

  test "a foreign-currency card purchase is booked at the amount charged in the account currency" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts; true }

    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    card.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    card.stubs(:raw_transactions_payload).returns([
      { "id" => "t-usd", "amount" => 1, "amountInAccountCurrency" => 5.95, "currencyCode" => "USD", "type" => "DEBIT",
        "status" => "POSTED", "date" => "2026-11-26", "description" => "Github" },
      { "id" => "t-brl", "amount" => 20, "amountInAccountCurrency" => nil, "currencyCode" => "BRL", "type" => "DEBIT",
        "status" => "POSTED", "date" => "2026-11-26", "description" => "Padaria" }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    PluggyAccount::Transactions::Processor.new(card).process

    usd = recorded.find { |r| r[:external_id] == "t-usd" }
    assert_equal 5.95.to_d, usd[:amount].to_d
    assert_equal "BRL", usd[:currency]
    assert_equal "USD", usd[:extra]["pluggy"]["fx_from"]
    assert_equal "1.0", usd[:extra]["pluggy"]["fx_amount"]

    brl = recorded.find { |r| r[:external_id] == "t-brl" }
    assert_equal 20.to_d, brl[:amount].to_d
    assert_equal "BRL", brl[:currency]
    assert_nil brl[:extra]["pluggy"]["fx_from"]
    # Each import replaces the pluggy metadata, so a field Pluggy stops
    # sending does not survive from an earlier sync.
    assert_equal [ "pluggy" ], brl[:replace_extra_namespaces]
  end

  test "a pending card transaction already on a bill is not pending" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    p = PluggyAccount::Transactions::Processor.new(card)

    on_bill = p.send(:build_extra_metadata, { "id" => "c1", "status" => "PENDING", "creditCardMetadata" => { "billPostDate" => "2026-12-03" } })
    refute on_bill["pluggy"]["pending"]

    authorization = p.send(:build_extra_metadata, { "id" => "c2", "status" => "PENDING", "creditCardMetadata" => {} })
    assert authorization["pluggy"]["pending"]
  end

  test "a pending bank transaction stays pending" do
    p = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    assert p.send(:build_extra_metadata, { "id" => "b1", "status" => "PENDING" })["pluggy"]["pending"]
  end

  test "pending transactions follow the instance's setting, which PLUGGY_INCLUDE_PENDING overrides" do
    imported = ->(setting:, env: nil) do
      recorded = []
      fake_adapter = Object.new
      fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts[:external_id]; true }
      acct = pluggy_accounts(:one)
      acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
      acct.stubs(:raw_transactions_payload).returns([
        { "id" => "posted", "amount" => 10, "status" => "POSTED", "date" => "2026-01-01" },
        { "id" => "pending", "amount" => 5, "status" => "PENDING", "date" => "2026-01-02" }
      ])
      PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)
      Setting.stubs(:syncs_include_pending).returns(setting)
      ClimateControl.modify(PLUGGY_INCLUDE_PENDING: env) do
        Rails.configuration.x.pluggy.include_pending = env.nil? || env != "0"
        PluggyAccount::Transactions::Processor.new(acct).process
      end
      recorded
    ensure
      Rails.configuration.x.pluggy.include_pending = true
    end

    assert_equal %w[posted pending], imported.call(setting: true)
    assert_equal %w[posted], imported.call(setting: false)
    assert_equal %w[posted pending], imported.call(setting: false, env: "1")
    assert_equal %w[posted], imported.call(setting: true, env: "0")
  end

  test "a row with an empty description is named after its merchant, else a default" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts; true }

    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    acct.stubs(:raw_transactions_payload).returns([
      { "id" => "t1", "amount" => 10, "date" => "2026-01-01", "description" => "", "merchant" => { "name" => "Padaria" } },
      { "id" => "t2", "amount" => 10, "date" => "2026-01-01", "description" => "" }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    result = PluggyAccount::Transactions::Processor.new(acct).process

    assert result[:success]
    assert_equal [ "Padaria", I18n.t("pluggy_items.transaction_default_name") ], recorded.map { |row| row[:name] }
  end

  test "a row without an amount or a date is skipped without failing the account" do
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**| true }

    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    acct.stubs(:raw_transactions_payload).returns([
      { "id" => "ok", "amount" => 10, "date" => "2026-01-01", "description" => "Coffee" },
      { "id" => "no-amount", "amount" => nil, "date" => "2026-01-01", "description" => "Broken" },
      { "id" => "no-date", "amount" => 10, "date" => nil, "description" => "Broken" }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    result = PluggyAccount::Transactions::Processor.new(acct).process

    assert result[:success]
    assert_equal 1, result[:imported]
    assert_equal %w[no-amount no-date], result[:skipped_ids]
  end

  test "a row that raises fails the account" do
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**| raise ActiveRecord::RecordInvalid }

    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    acct.stubs(:raw_transactions_payload).returns([ { "id" => "t1", "amount" => 10, "date" => "2026-01-01", "description" => "Coffee" } ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    result = PluggyAccount::Transactions::Processor.new(acct).process

    assert_not result[:success]
    assert_equal 1, result[:failed]
  end

  test "a card authorization left pending long ago is not imported" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts[:external_id]; true }
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    card.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    purchase = "2024-11-27T21:11:00.000Z"
    card.stubs(:raw_transactions_payload).returns([
      { "id" => "whole", "amount" => 299, "status" => "PENDING", "date" => purchase,
        "creditCardMetadata" => { "purchaseDate" => purchase, "installmentNumber" => 1, "totalInstallments" => 6 } },
      { "id" => "first", "amount" => 49.85, "status" => "POSTED", "date" => purchase,
        "creditCardMetadata" => { "purchaseDate" => purchase, "installmentNumber" => 1, "totalInstallments" => 6, "billId" => "b1" } },
      { "id" => "recent", "amount" => 30, "status" => "PENDING", "date" => 2.days.ago.iso8601 },
      { "id" => "on-bill", "amount" => 40, "status" => "PENDING", "date" => 40.days.ago.iso8601,
        "creditCardMetadata" => { "billPostDate" => 5.days.from_now.to_date.iso8601 } }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    Setting.stubs(:syncs_include_pending).returns(true)

    PluggyAccount::Transactions::Processor.new(card).process

    assert_equal %w[first recent on-bill], recorded
  end

  test "a bank transaction left pending is still imported" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts[:external_id]; true }
    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    acct.stubs(:raw_transactions_payload).returns([
      { "id" => "old", "amount" => 10, "status" => "PENDING", "date" => "2024-01-02" }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    Setting.stubs(:syncs_include_pending).returns(true)

    PluggyAccount::Transactions::Processor.new(acct).process

    assert_equal %w[old], recorded
  end

  test "installments dated on the purchase move to the month of their bill" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    p = PluggyAccount::Transactions::Processor.new(card)
    meta = ->(number, extra = {}) { { "creditCardMetadata" => { "purchaseDate" => "2024-11-27T21:11:00.000Z", "installmentNumber" => number, "totalInstallments" => 6 }.merge(extra) } }
    stacked = Date.new(2024, 11, 29)

    assert_equal stacked, p.send(:installment_date, meta.(1), stacked)
    assert_equal Date.new(2024, 12, 27), p.send(:installment_date, meta.(2), stacked)
    assert_equal Date.new(2025, 4, 27), p.send(:installment_date, meta.(6), stacked)

    # Already in its month, or dated by its bill: kept.
    assert_equal Date.new(2025, 1, 5), p.send(:installment_date, meta.(3), Date.new(2025, 1, 5))
    assert_equal stacked, p.send(:installment_date, meta.(4, "billPostDate" => "2024-11-29"), stacked)
  end

  # XP sends an older purchase's installments 2 to 6 on one day, each on its
  # own bill; Nubank sends installments paid ahead together on the bill they
  # were charged on, and installment 2 of a late-month purchase on the next
  # bill's first days. Only the first are moved.
  test "installments dated together are moved only when each is on its own bill" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    purchase = "2024-11-27T21:11:00.000Z"
    row = ->(id, number, date, bill) {
      { "id" => id, "date" => date, "creditCardMetadata" => { "purchaseDate" => purchase, "installmentNumber" => number, "totalInstallments" => 6, "billId" => bill } }
    }
    stacked = (2..6).map { |n| row.("xp-#{n}", n, "2024-11-29T03:00:00.000Z", "bill-#{n}") }
    ahead = (2..6).map { |n| row.("nu-#{n}", n, "2024-11-28T03:00:00.000Z", "bill-ahead") }
    alone = row.("nu-late", 2, "2024-12-03T03:00:00.000Z", "bill-dec")
    card.stubs(:raw_transactions_payload).returns(stacked + ahead + [ alone ])
    p = PluggyAccount::Transactions::Processor.new(card)

    assert_equal Date.new(2024, 12, 27), p.send(:installment_date, stacked.first, Date.new(2024, 11, 29))
    assert_equal Date.new(2025, 4, 27), p.send(:installment_date, stacked.last, Date.new(2024, 11, 29))
    assert_equal Date.new(2024, 11, 28), p.send(:installment_date, ahead.last, Date.new(2024, 11, 28))
    assert_equal Date.new(2024, 12, 3), p.send(:installment_date, alone, Date.new(2024, 12, 3))
  end

  test "installment dates are left alone on bank accounts" do
    p = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    data = { "creditCardMetadata" => { "purchaseDate" => "2024-11-27", "installmentNumber" => 3 } }
    assert_equal Date.new(2024, 11, 29), p.send(:installment_date, data, Date.new(2024, 11, 29))
  end

  # The rows Pluggy's card balance counts but Sure books after today, valued
  # and dated as they are booked.
  test "scheduled_total adds up the rows booked after today, as their entries are signed" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    card.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    bill = { "creditCardMetadata" => { "billPostDate" => "2026-07-10" } }
    card.stubs(:raw_transactions_payload).returns([
      { "id" => "today", "amount" => 500, "date" => "2026-06-15", "status" => "POSTED" },
      { "id" => "installment", "amount" => 50, "date" => "2026-07-10", "status" => "PENDING" }.merge(bill),
      { "id" => "refund", "amount" => -20, "date" => "2026-07-10", "status" => "POSTED" }.merge(bill),
      { "id" => "usd", "amount" => 1, "amountInAccountCurrency" => 5.5, "currencyCode" => "USD", "date" => "2026-07-01", "status" => "POSTED" },
      { "id" => "usd-unconverted", "amount" => 3, "currencyCode" => "USD", "date" => "2026-07-01", "status" => "POSTED" },
      { "id" => "authorization", "amount" => 40, "date" => "2026-06-20", "status" => "PENDING", "creditCardMetadata" => {} },
      { "id" => "old-installment", "amount" => 30, "date" => "2026-05-22", "status" => "POSTED",
        "creditCardMetadata" => { "installmentNumber" => 3, "purchaseDate" => "2026-05-20" } },
      { "id" => "no-amount", "date" => "2026-07-10", "status" => "POSTED" }
    ])

    Setting.stubs(:syncs_include_pending).returns(true)

    total = PluggyAccount::Transactions::Processor.new(card).scheduled_total(today: Date.new(2026, 6, 15))

    # 50 - 20 + 5.5 + 30: the old installment moves to July's bill; the
    # authorization is pending, and the USD row is booked in USD.
    assert_equal BigDecimal("65.5"), total
  end

  # Codes from Pluggy's GET /categories.
  test "money moved between the holder's accounts or into investments is imported as a funds movement" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts; true }
    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    codes = {
      "04020000" => "funds_movement", # Same person transfer - PIX
      "04000000" => "funds_movement", # Same person transfer
      "03010000" => "funds_movement", # Automatic investment
      "03020000" => "funds_movement", # Fixed income
      "04010000" => nil,              # Same person transfer - CASH
      "03060000" => nil,              # Proceeds interests and dividends
      "05100000" => nil,              # Credit card payment
      "05070000" => nil,              # Transfer - PIX
      "11010000" => nil,              # Eating out
      nil => nil
    }
    acct.stubs(:raw_transactions_payload).returns(codes.keys.each_with_index.map { |code, i|
      { "id" => "t#{i}", "amount" => -10, "date" => "2026-11-01", "status" => "POSTED", "categoryId" => code }.compact
    })
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    PluggyAccount::Transactions::Processor.new(acct).process

    codes.each_with_index do |(code, kind), i|
      row = recorded.find { |r| r[:external_id] == "t#{i}" }
      if kind
        assert_equal kind, row[:kind], "categoryId #{code.inspect}"
        assert_equal code, row[:extra]["pluggy"]["category_id"]
      else
        assert_nil row[:kind], "categoryId #{code.inspect}"
      end
    end
  end

  test "the funds movement hint leaves an edited row and a confirmed transfer alone" do
    family = pluggy_accounts(:one).pluggy_item.family
    checking = family.accounts.create!(name: "Conta", balance: 0, currency: "BRL", accountable: Depository.new)
    broker = family.accounts.create!(name: "Corretora", balance: 0, currency: "BRL", accountable: Investment.new)
    pluggy_account = pluggy_accounts(:one)
    AccountProvider.create!(account: checking, provider: pluggy_account)

    new_row = { "id" => "new", "amount" => -100, "date" => "2026-11-01", "status" => "POSTED", "categoryId" => "03010000", "description" => "Aplicação" }
    edited = { "id" => "edited", "amount" => -50, "date" => "2026-11-02", "status" => "POSTED", "categoryId" => "03010000", "description" => "Aplicação" }
    edited_entry = checking.entries.create!(name: "Aplicação", date: Date.new(2026, 11, 2), amount: 50, currency: "BRL", source: "pluggy",
                                            external_id: "edited", user_modified: true, entryable: Transaction.new(kind: "standard"))
    # Paired with the broker account, so the transfer makes it a contribution.
    sent = { "id" => "sent", "amount" => -30, "date" => "2026-11-03", "status" => "POSTED", "categoryId" => "03010000", "description" => "Aplicação" }
    sent_entry = checking.entries.create!(name: "Aplicação", date: Date.new(2026, 11, 3), amount: 30, currency: "BRL", source: "pluggy",
                                          external_id: "sent", entryable: Transaction.new(kind: "investment_contribution"))
    received = broker.entries.create!(name: "Aplicação", date: Date.new(2026, 11, 3), amount: -30, currency: "BRL", entryable: Transaction.new(kind: "funds_movement"))
    Transfer.create!(outflow_transaction: sent_entry.transaction, inflow_transaction: received.transaction, status: "confirmed")

    pluggy_account.update!(raw_transactions_payload: [ new_row, edited, sent ])
    PluggyAccount::Transactions::Processor.new(pluggy_account).process

    assert_equal "funds_movement", checking.entries.find_by!(external_id: "new").transaction.kind
    assert_equal "standard", edited_entry.reload.transaction.kind
    assert_equal "investment_contribution", sent_entry.reload.transaction.kind
  end
end
