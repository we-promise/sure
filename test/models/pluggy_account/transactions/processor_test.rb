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

  test "a row whose sign disagrees with its type is told apart, on a bank account and on a card" do
    bank = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    assert_not bank.send(:sign_mismatch?, { "amount" => 100, "type" => "CREDIT" }.with_indifferent_access)
    assert_not bank.send(:sign_mismatch?, { "amount" => -100, "type" => "DEBIT" }.with_indifferent_access)
    assert bank.send(:sign_mismatch?, { "amount" => 100, "type" => "DEBIT" }.with_indifferent_access)
    assert_not bank.send(:sign_mismatch?, { "amount" => 100 }.with_indifferent_access), "no type, nothing to compare"

    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    card_processor = PluggyAccount::Transactions::Processor.new(card)
    assert_not card_processor.send(:sign_mismatch?, { "amount" => 75, "type" => "DEBIT" }.with_indifferent_access)
    assert_not card_processor.send(:sign_mismatch?, { "amount" => -150, "type" => "CREDIT" }.with_indifferent_access)
    assert card_processor.send(:sign_mismatch?, { "amount" => -150, "type" => "DEBIT" }.with_indifferent_access)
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

  # The column stores four places, but duplicate matching compares the
  # amount before it is stored: 55.900000000001 would never match a manual
  # entry of 55.90.
  test "money is rounded to its currency's precision before it is imported" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts; true }

    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    card.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    card.stubs(:raw_transactions_payload).returns([
      { "id" => "t-float", "amount" => 55.900000000001, "currencyCode" => "BRL", "status" => "POSTED", "date" => "2026-11-26", "description" => "Mercado" },
      { "id" => "t-usd", "amount" => 1.004999999, "amountInAccountCurrency" => 5.9549999999, "currencyCode" => "USD",
        "status" => "POSTED", "date" => "2026-11-26", "description" => "Github" }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    PluggyAccount::Transactions::Processor.new(card).process

    assert_equal BigDecimal("55.9"), recorded.find { |r| r[:external_id] == "t-float" }[:amount]
    usd = recorded.find { |r| r[:external_id] == "t-usd" }
    assert_equal BigDecimal("5.95"), usd[:amount]
    assert_equal "1.0", usd[:extra]["pluggy"]["fx_amount"]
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
    configured = Rails.configuration.x.pluggy.include_pending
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
      Rails.configuration.x.pluggy.include_pending = configured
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

  # Bill periods come from the rows that are not installment 2 or later:
  # b-nov runs Nov 4 to Dec 2, b-dec Dec 3 to Jan 2, and so on.
  def card_with_bills(installments)
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    purchases = %w[2024-11-04 2024-12-02 2024-12-03 2025-01-02 2025-01-03 2025-02-02 2025-02-03 2025-03-02 2025-03-03 2025-04-02 2025-04-03 2025-05-02]
    bills = %w[b-nov b-nov b-dec b-dec b-jan b-jan b-feb b-feb b-mar b-mar b-apr b-apr]
    others = purchases.zip(bills).each_with_index.map do |(date, bill), i|
      { "id" => "other-#{i}", "date" => "#{date}T15:00:00.000Z", "creditCardMetadata" => { "billId" => bill } }
    end
    card.stubs(:raw_transactions_payload).returns(others + installments)
    PluggyAccount::Transactions::Processor.new(card)
  end

  test "a closed bill whose rows do not add up to its total is reported; a bill the snapshot holds only part of is not" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    card.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1))
    card.raw_bills_payload = [
      { "id" => "b-jun", "dueDate" => "2026-06-10T00:00:00.000Z", "billClosingDate" => "2026-06-03T00:00:00.000Z", "totalAmount" => 150 },
      { "id" => "b-jul", "dueDate" => "2026-07-10T00:00:00.000Z", "billClosingDate" => "2026-07-03T00:00:00.000Z", "totalAmount" => 999 },
      { "id" => "b-aug", "dueDate" => "2026-08-10T00:00:00.000Z", "billClosingDate" => "2026-08-03T00:00:00.000Z", "totalAmount" => 100.0021 }
    ]
    row = ->(id, date, amount, bill, **extra) { { "id" => id, "date" => "#{date}T12:00:00.000Z", "amount" => amount, "currencyCode" => "BRL", "status" => "POSTED", "creditCardMetadata" => { "billId" => bill } }.merge(extra.transform_keys(&:to_s)) }
    rows = [
      row.call("jul-1", "2026-06-01", 50, "b-jul"),
      row.call("aug-1", "2026-07-02", 60, "b-aug"),
      row.call("aug-usd", "2026-07-20", 8, "b-aug", currencyCode: "USD", amountInAccountCurrency: 40),
      row.call("pay-jul", "2026-07-08", -999, "b-aug", categoryId: "05100000")
    ]
    card.stubs(:raw_transactions_payload).returns(rows)

    assert_empty PluggyAccount::Transactions::Processor.new(card).bill_total_mismatches,
                 "b-aug adds up (the foreign row at what the bill charged, the payment left out); b-jul starts before the snapshot"

    card.stubs(:raw_transactions_payload).returns(rows + [ row.call("aug-2", "2026-07-25", 0.5, "b-aug") ])
    assert_equal [ { bill_id: "b-aug", due_date: "2026-08-10", difference: "0.5" } ],
                 PluggyAccount::Transactions::Processor.new(card).bill_total_mismatches
  end

  test "a bank account has no bills to check" do
    assert_empty PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one)).bill_total_mismatches
  end

  def installment(id, number, date, bill, total: 6, purchase: "2024-11-27T21:11:00.000Z", **extra)
    meta = { "purchaseDate" => purchase, "installmentNumber" => number, "totalInstallments" => total, "billId" => bill }.merge(extra.transform_keys(&:to_s)).compact
    { "id" => id, "date" => date, "creditCardMetadata" => meta }
  end

  # XP sends an older purchase's installments 2 to 6 on the purchase's days,
  # each on its own bill: each moves to its bill's month.
  test "installments dated outside their own bill move to the month of that bill" do
    bills = %w[b-dec b-jan b-feb b-mar b-apr]
    stacked = (2..6).map { |n| installment("xp-#{n}", n, "2024-11-29T03:00:00.000Z", bills[n - 2]) }
    p = card_with_bills(stacked)

    assert_equal [ Date.new(2024, 12, 27), Date.new(2025, 1, 27), Date.new(2025, 2, 27), Date.new(2025, 3, 27), Date.new(2025, 4, 27) ],
      stacked.map { |row| p.send(:installment_date, row, Date.new(2024, 11, 29)) }
  end

  test "installment 2 of a purchase in two, alone outside its bill, moves too" do
    row = installment("two-2", 2, "2024-11-20T03:00:00.000Z", "b-dec", total: 2, purchase: "2024-11-20T10:00:00.000Z")
    p = card_with_bills([ row ])

    assert_equal Date.new(2024, 12, 20), p.send(:installment_date, row, Date.new(2024, 11, 20))
  end

  # Nubank sends installments paid ahead on the bill they were charged on,
  # and installment 2 of a late-month purchase in the next bill's first days.
  test "installments dated inside their own bill keep their date" do
    ahead = (2..6).map { |n| installment("nu-#{n}", n, "2024-11-28T03:00:00.000Z", "b-nov") }
    late = installment("nu-late", 2, "2024-12-03T03:00:00.000Z", "b-dec")
    p = card_with_bills(ahead + [ late ])

    ahead.each { |row| assert_equal Date.new(2024, 11, 28), p.send(:installment_date, row, Date.new(2024, 11, 28)) }
    assert_equal Date.new(2024, 12, 3), p.send(:installment_date, late, Date.new(2024, 12, 3))
  end

  test "an installment with no bill, or a bill of unknown dates, keeps its date" do
    no_bill = installment("amazon-3", 3, "2024-11-27T03:00:00.000Z", nil)
    unknown = installment("lone-2", 2, "2024-11-27T03:00:00.000Z", "b-only-installments")
    p = card_with_bills([ no_bill.merge("status" => "PENDING"), unknown ])

    assert_equal Date.new(2024, 11, 27), p.send(:installment_date, no_bill, Date.new(2024, 11, 27))
    assert_equal Date.new(2024, 11, 27), p.send(:installment_date, unknown, Date.new(2024, 11, 27))
  end

  test "installment 1 and an installment dated by its bill keep their date" do
    first = installment("first", 1, "2024-11-29T03:00:00.000Z", "b-nov")
    posted = installment("posted", 4, "2024-11-29T03:00:00.000Z", "b-feb", billPostDate: "2024-11-29")
    p = card_with_bills([ first, posted ])

    assert_equal Date.new(2024, 11, 29), p.send(:installment_date, first, Date.new(2024, 11, 29))
    assert_equal Date.new(2024, 11, 29), p.send(:installment_date, posted, Date.new(2024, 11, 29))
  end

  # Two equal purchases on one day: one sent stacked, the other already in
  # its bill's month. Each follows its own bill.
  test "two identical purchases each follow their own bill" do
    stacked = installment("a-2", 2, "2024-11-27T03:00:00.000Z", "b-dec")
    dated = installment("b-2", 2, "2024-12-27T03:00:00.000Z", "b-dec")
    p = card_with_bills([ stacked, dated ])

    assert_equal Date.new(2024, 12, 27), p.send(:installment_date, stacked, Date.new(2024, 11, 27))
    assert_equal Date.new(2024, 12, 27), p.send(:installment_date, dated, Date.new(2024, 12, 27))
  end

  # A sync with a window brings a bill's installments without its other
  # rows; the closing dates of the bills still place them.
  test "a bill's closing dates give its span when its rows are not in the snapshot" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    card.raw_bills_payload = [
      { "id" => "b-nov", "dueDate" => "2024-11-10T00:00:00.000Z", "billClosingDate" => "2024-11-03T00:00:00.000Z" },
      { "id" => "b-dec", "dueDate" => "2024-12-10T00:00:00.000Z", "billClosingDate" => "2024-12-03T00:00:00.000Z" },
      { "id" => "b-jan", "dueDate" => "2025-01-10T00:00:00.000Z", "billClosingDate" => "2025-01-03T00:00:00.000Z" }
    ]
    stacked = installment("xp-3", 3, "2024-11-27T03:00:00.000Z", "b-jan", purchase: "2024-11-27T10:00:00.000Z")
    in_place = installment("nu-2", 2, "2024-12-02T03:00:00.000Z", "b-dec", purchase: "2024-11-02T10:00:00.000Z")
    card.stubs(:raw_transactions_payload).returns([ stacked, in_place ])
    p = PluggyAccount::Transactions::Processor.new(card)

    assert_equal Date.new(2025, 1, 27), p.send(:installment_date, stacked, Date.new(2024, 11, 27))
    assert_equal Date.new(2024, 12, 2), p.send(:installment_date, in_place, Date.new(2024, 12, 2))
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
    card.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1, entries: Entry.none))
    bill = { "creditCardMetadata" => { "billPostDate" => "2026-07-10", "billId" => "b-jul" } }
    card.stubs(:raw_transactions_payload).returns([
      { "id" => "today", "amount" => 500, "date" => "2026-06-15", "status" => "POSTED" },
      { "id" => "installment", "amount" => 50, "date" => "2026-07-10", "status" => "PENDING" }.merge(bill),
      { "id" => "refund", "amount" => -20, "date" => "2026-07-10", "status" => "POSTED" }.merge(bill),
      { "id" => "usd", "amount" => 1, "amountInAccountCurrency" => 5.5, "currencyCode" => "USD", "date" => "2026-07-01", "status" => "POSTED" },
      { "id" => "usd-unconverted", "amount" => 3, "currencyCode" => "USD", "date" => "2026-07-01", "status" => "POSTED" },
      { "id" => "authorization", "amount" => 40, "date" => "2026-06-20", "status" => "PENDING", "creditCardMetadata" => {} },
      { "id" => "old-installment", "amount" => 30, "date" => "2026-05-22", "status" => "POSTED",
        "creditCardMetadata" => { "installmentNumber" => 3, "purchaseDate" => "2026-05-20", "billId" => "b-jul" } },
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

  test "the name joins the merchant to the bank's description when both come and differ" do
    p = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    name = ->(row) { p.send(:transaction_name, row.with_indifferent_access) }

    assert_equal "Netflix - PAGO NETFLIX SERV", name.call("description" => "PAGO NETFLIX SERV", "merchant" => { "name" => "Netflix" })
    assert_equal "NETFLIX", name.call("description" => "NETFLIX", "merchant" => { "name" => "Netflix" })
    assert_equal "PIX ENVIADO", name.call("description" => "PIX ENVIADO")
    assert_equal "PIX ENVIADO ", name.call("description" => "PIX ENVIADO "), "the description is kept as Pluggy sends it"
    assert_equal "Netflix", name.call("description" => "", "merchant" => { "name" => "Netflix" })
    assert_equal I18n.t("pluggy_items.transaction_default_name"), name.call({})
  end

  test "a posted row does not take over another purchase's pending row of the same amount" do
    pluggy_account = pluggy_accounts(:one)
    account = accounts(:depository)
    AccountProvider.create!(account: account, provider: pluggy_account)
    Setting.stubs(:syncs_include_pending).returns(true)
    pending_row = { "id" => "auth-A", "amount" => -80, "status" => "PENDING", "date" => 3.days.ago.iso8601, "description" => "Padaria" }
    posted_row = { "id" => "post-B", "amount" => -80, "status" => "POSTED", "date" => Time.current.iso8601, "description" => "Farmácia" }

    pluggy_account.update!(raw_transactions_payload: [ pending_row ])
    PluggyAccount::Transactions::Processor.new(pluggy_account.reload).process
    first = account.entries.find_by!(external_id: "auth-A")
    first.update!(notes: "Pão")

    pluggy_account.update!(raw_transactions_payload: [ posted_row, pending_row ])
    PluggyAccount::Transactions::Processor.new(pluggy_account.reload).process

    assert_equal [ "auth-A", "Pão" ], first.reload.values_at(:external_id, :notes)
    assert_nil account.entries.find_by!(external_id: "post-B").notes
  end

  test "a row that books an entry typed by hand takes that entry instead of doubling it" do
    pluggy_account, account = linked_bank_account
    manual = account.entries.create!(name: "Padaria", date: Date.new(2026, 12, 10), amount: 80, currency: account.currency, entryable: Transaction.new)

    import(pluggy_account, { "id" => "post-A", "amount" => -80, "status" => "POSTED", "date" => "2026-12-10T12:00:00.000Z", "description" => "PADARIA SA" })

    assert_equal [ "post-A", "pluggy" ], manual.reload.values_at(:external_id, :source)
    assert_equal 1, account.entries.where(amount: 80, date: Date.new(2026, 12, 10)).count
  end

  test "a row that books an entry scheduled ahead takes that entry instead of doubling it" do
    pluggy_account, account = linked_bank_account
    scheduled = account.entries.create!(name: "Aluguel", date: Date.new(2026, 12, 10), amount: 1500, currency: account.currency,
                                        entryable: Transaction.new, created_at: Time.zone.local(2026, 12, 1))

    import(pluggy_account, { "id" => "post-rent", "amount" => -1500, "status" => "POSTED", "date" => "2026-12-11T12:00:00.000Z", "description" => "TED ALUGUEL" })

    assert_equal [ "post-rent", Date.new(2026, 12, 11) ], scheduled.reload.values_at(:external_id, :date)
    assert_equal 1, account.entries.where(amount: 1500).count
  end

  private
    def linked_bank_account
      pluggy_account = pluggy_accounts(:one)
      account = accounts(:depository)
      AccountProvider.create!(account: account, provider: pluggy_account)
      [ pluggy_account.reload, account ]
    end

    def import(pluggy_account, *rows)
      pluggy_account.update!(raw_transactions_payload: rows)
      PluggyAccount::Transactions::Processor.new(pluggy_account.reload).process
    end
end
