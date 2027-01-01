# frozen_string_literal: true

require "test_helper"

class OpenBankingIoAccount::ProcessorTest < ActiveSupport::TestCase
  include OpenBankingIoConnection

  setup do
    @item = create_open_banking_io_item
  end

  test "money out is positive and money in negative" do
    provider_account = process([ open_banking_io_transaction("out"), open_banking_io_transaction("in", credit_debit_indicator: "CRDT", debtor_name: "Employer") ])

    assert_equal [ 12.34, "Shop" ], entry(provider_account, "out").then { |entry| [ entry.amount, entry.name ] }
    assert_equal [ -12.34, "Employer" ], entry(provider_account, "in").then { |entry| [ entry.amount, entry.name ] }
  end

  test "an entry is named after the counterparty, else the bank's text, and keeps the rest as notes" do
    provider_account = process([
      open_banking_io_transaction("both", note: "Table 4"),
      open_banking_io_transaction("text", creditor_name: " ", remittance_information: "Card\n  payment"),
      open_banking_io_transaction("none", creditor_name: nil, remittance_information: nil)
    ])

    assert_equal [ [ "Shop", "Lunch\nTable 4" ], [ "Card payment", nil ], [ I18n.t("transactions.unknown_name"), nil ] ],
                 %w[both text none].map { |id| entry(provider_account, id).then { |entry| [ entry.name, entry.notes ] } }
  end

  test "only a named shop becomes a merchant" do
    provider_account = process([
      open_banking_io_transaction("shop"),
      open_banking_io_transaction("placeholder", creditor_name: "CARD-1234"),
      open_banking_io_transaction("income", credit_debit_indicator: "CRDT", debtor_name: "Employer")
    ])

    assert_equal [ "Shop", nil, nil ], %w[shop placeholder income].map { |id| entry(provider_account, id).transaction.merchant&.name }
  end

  test "a row it cannot read is reported and the others are imported" do
    bad = { "sign" => { credit_debit_indicator: nil }, "amount" => { amount: nil }, "garbled" => { amount: "secret" }, "date" => { date: nil } }
    provider_account = nil

    assert_difference -> { DebugLogEntry.where(provider_key: "open_banking_io").count }, 1 do
      provider_account = process([ open_banking_io_transaction("good") ] + bad.map { |id, overrides| open_banking_io_transaction(id, **overrides) }, expected: false)
    end

    assert_equal [ "good" ], provider_account.account.entries.where(source: "open_banking_io").pluck(:external_id)
    logged = DebugLogEntry.where(provider_key: "open_banking_io").last.metadata
    assert_equal bad.keys.sort, logged["failures"].pluck("transaction_id").sort
    assert_not_includes logged.to_json, "secret"
  end

  test "imports the oldest first" do
    dates = []
    Account::ProviderImportAdapter.any_instance.stubs(:import_transaction).with { |date:, **| dates << date; true }
    process([ open_banking_io_transaction("new", date: "2026-05-04"), open_banking_io_transaction("old", date: "2026-04-01") ])

    assert_equal [ Date.new(2026, 4, 1), Date.new(2026, 5, 4) ], dates
  end

  test "sets the balance the bank reports, as an amount owed on a card" do
    assert_equal 100.5, process([]).account.reload.balance
    card = process([], id: "card", accountable: CreditCard.new, balances: [ { "type" => "ITBD", "amount" => "-250.00" } ])
    assert_equal 250, card.account.reload.balance
  end

  test "leaves the balance alone when the bank has never reported one" do
    provider_account = link_open_banking_io_account(@item, "a1", balances: [])
    provider_account.account.update!(balance: 75)
    provider_account.update!(raw_transactions_payload: [])

    OpenBankingIoAccount::Processor.new(provider_account).process

    assert_equal 75, provider_account.account.reload.balance
    assert_not provider_account.account.has_current_anchor?
  end

  test "fetched transactions are imported once, not again into the next account it is linked to" do
    provider_account = process([ open_banking_io_transaction("t1") ])
    provider_account.account_provider.destroy!
    other = @item.family.accounts.create!(name: "Other", balance: 0, currency: "DKK", accountable: Depository.new)
    AccountProvider.create!(account: other, provider: provider_account)

    assert OpenBankingIoAccount::Processor.new(provider_account.reload).process
    assert_empty other.entries
  end

  test "a balance the bank has not confirmed since is kept on its own day" do
    provider_account = nil
    travel_to(Time.utc(2026, 5, 1, 12)) { provider_account = process([]) }
    travel_to Time.utc(2026, 5, 14, 12) do
      provider_account.upsert_open_banking_io_snapshot!(open_banking_io_account_data("a1", balances: [ { "type" => "ITBD", "amount" => "100.50", "captured_at" => "2026-05-01T12:00:00Z" } ]))
      provider_account.update!(raw_transactions_payload: [])
      OpenBankingIoAccount::Processor.new(provider_account).process
    end

    assert_equal [ Date.new(2026, 5, 1) ], provider_account.account.entries.valuations.pluck(:date)
  end

  test "a bank that names no currency leaves the account's own" do
    provider_account = link_open_banking_io_account(@item, "a1", currency: nil)
    provider_account.account.update!(currency: "DKK")
    provider_account.update!(raw_transactions_payload: [ open_banking_io_transaction("t1").merge("currency" => nil) ])

    OpenBankingIoAccount::Processor.new(provider_account).process

    assert_equal "DKK", provider_account.account.reload.currency
    assert_equal "DKK", provider_account.account.entries.find_by!(external_id: "t1").currency

    provider_account.upsert_open_banking_io_snapshot!(open_banking_io_account_data("a1", currency: "HUF"))
    provider_account.update!(raw_transactions_payload: [])
    OpenBankingIoAccount::Processor.new(provider_account).process

    assert_equal "HUF", provider_account.account.reload.currency
  end

  test "money in of zero finds its earlier copy too" do
    provider_account = link_open_banking_io_account(@item, "a1")
    earlier = add_entry(provider_account, "replaced", source: "open_banking_io", amount: 0)
    provider_account.update!(raw_transactions_payload: [ open_banking_io_transaction("new", amount: "0.00", credit_debit_indicator: "CRDT") ])

    OpenBankingIoAccount::Processor.new(provider_account).process

    assert_equal "new", earlier.reload.external_id
  end

  test "an entry from before keeps its place when its transaction comes back under a new id" do
    provider_account = link_open_banking_io_account(@item, "a1")
    earlier = { "other-provider" => "enable_banking", "replaced" => "open_banking_io", "still-there" => "open_banking_io" }
      .map { |id, source| add_entry(provider_account, id, source: source) }
    { "other-amount" => { amount: 99 }, "other-day" => { date: Date.new(2026, 5, 5) }, "other-currency" => { currency: "EUR" } }
      .each { |id, attributes| add_entry(provider_account, id, source: "enable_banking", **attributes) }
    later = add_entry(provider_account, "later-old", source: "enable_banking", date: Date.new(2026, 5, 6))
    rows = %w[still-there new-1 new-2 new-3].map { |id| open_banking_io_transaction(id) } << open_banking_io_transaction("later", date: "2026-05-06")
    provider_account.update!(raw_transactions_payload: rows)

    assert_queries_match(/"external_id" NOT IN/, count: 1) { assert OpenBankingIoAccount::Processor.new(provider_account).process }

    assert_equal [ %w[later open_banking_io], %w[new-1 open_banking_io], %w[new-2 open_banking_io], %w[new-3 open_banking_io], %w[other-amount enable_banking],
                   %w[other-currency enable_banking], %w[other-day enable_banking], %w[still-there open_banking_io] ],
                 provider_account.account.entries.where.not(external_id: nil).pluck(:external_id, :source).sort
    assert_equal %w[new-1 new-2 still-there later], [ *earlier, later ].map { |entry| entry.reload.external_id }
  end

  test "another provider that still syncs the account keeps its entries" do
    provider_account = link_open_banking_io_account(@item, "a1")
    AccountProvider.create!(account: provider_account.account, provider: lunchflow_accounts(:investment_account))
    theirs = add_entry(provider_account, "theirs", source: "lunchflow")
    provider_account.update!(raw_transactions_payload: [ open_banking_io_transaction("ours") ])

    OpenBankingIoAccount::Processor.new(provider_account.reload).process

    assert_equal [ "theirs", "lunchflow" ], theirs.reload.then { |entry| [ entry.external_id, entry.source ] }
  end

  private
    def add_entry(provider_account, external_id, source:, **attributes)
      provider_account.account.entries.create!(date: Date.new(2026, 5, 4), name: "Shop", amount: 12.34, currency: "DKK", source: source,
                                               external_id: external_id, entryable: Transaction.new, **attributes)
    end

    def process(transactions, id: "a1", expected: true, **overrides)
      link_open_banking_io_account(@item, id, **overrides).tap do |provider_account|
        provider_account.update!(raw_transactions_payload: transactions)
        assert_equal expected, OpenBankingIoAccount::Processor.new(provider_account).process
      end
    end

    def entry(provider_account, external_id)
      provider_account.account.entries.find_by!(external_id: external_id, source: "open_banking_io")
    end
end
