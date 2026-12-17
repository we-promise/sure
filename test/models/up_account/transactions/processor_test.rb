require "test_helper"

class UpAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @up_item = UpItem.create!(family: @family, name: "Up", access_token: "tok")
    @up_account = UpAccount.create!(
      up_item: @up_item, name: "Spending", account_id: "acc_1", currency: "AUD"
    )
    @account = Account.create!(
      family: @family, name: "Spending",
      accountable: Depository.new(subtype: "checking"), balance: 100, currency: "AUD"
    )
    AccountProvider.create!(account: @account, provider: @up_account)
  end

  # Importing must not create categories as a side effect: a family that has none
  # (deliberately cleared, or pre-onboarding) keeps none, and transactions stay
  # uncategorised until the user sets up categories themselves.
  test "does not bootstrap default categories during import" do
    assert_equal 0, @family.categories.count, "family starts with no categories"

    @up_account.update!(raw_transactions_payload: [
      {
        "id" => "tx_1",
        "status" => "SETTLED",
        "description" => "Woolworths",
        "amount" => { "currencyCode" => "AUD", "value" => "-40.00", "valueInBaseUnits" => -4000 },
        "settledAt" => "2026-01-15T00:00:00+11:00",
        "createdAt" => "2026-01-15T00:00:00+11:00",
        "account_id" => "acc_1",
        "category_id" => "groceries"
      }
    ])

    result = UpAccount::Transactions::Processor.new(@up_account).process

    assert result[:success]
    assert_equal 0, @family.categories.reload.count, "import must not create categories"

    entry = @account.entries.find_by(external_id: "up_tx_1")
    assert_not_nil entry, "the transaction was still imported"
    assert_nil entry.transaction.category_id, "stays uncategorised when the family has no categories"
  end

  # With the default categories present, the same Up category resolves and is applied.
  test "applies matched categories when the family already has them" do
    @family.categories.bootstrap!

    @up_account.update!(raw_transactions_payload: [
      {
        "id" => "tx_2",
        "status" => "SETTLED",
        "description" => "Woolworths",
        "amount" => { "currencyCode" => "AUD", "value" => "-40.00", "valueInBaseUnits" => -4000 },
        "settledAt" => "2026-01-15T00:00:00+11:00",
        "createdAt" => "2026-01-15T00:00:00+11:00",
        "account_id" => "acc_1",
        "category_id" => "groceries"
      }
    ])

    UpAccount::Transactions::Processor.new(@up_account).process

    entry = @account.entries.find_by(external_id: "up_tx_2")
    assert_equal "Groceries", entry.transaction.category&.name
  end

  test "keeps a receipt matched to a hold that vanished, as an entry no later booking takes by amount" do
    receipt = create_pending_entry("up_hold", true)
    attach_receipt(receipt)

    pruned = UpAccount::Transactions::Processor.new(@up_account).send(:prune_stale_pending_entries, [])

    assert_equal 0, pruned
    receipt.reload
    assert receipt.transaction.from_receipt?
    assert_equal [ nil, nil ], [ receipt.external_id, receipt.source ]
    assert_not receipt.transaction.pending?

    booking = Account::ProviderImportAdapter.new(@account).import_transaction(
      external_id: "up_bookshop", amount: 10, currency: "AUD", date: 8.days.ago.to_date, name: "Bookshop", source: "up"
    )

    assert_not_equal receipt.id, booking.id
    assert_equal [ "up_hold", 10.days.ago.to_date ], [ receipt.reload.name, receipt.date ]
  end

  test "a payment on a released receipt's own day and amount gets its own entry, while a manual receipt is still claimed" do
    released = create_pending_entry("up_hold", true)
    attach_receipt(released)
    UpAccount::Transactions::Processor.new(@up_account).send(:prune_stale_pending_entries, [])
    adapter = Account::ProviderImportAdapter.new(@account)

    payment = adapter.import_transaction(
      external_id: "up_other", amount: 10, currency: "AUD", date: released.date, name: "Bookshop", source: "up"
    )

    assert_not_equal released.id, payment.id
    assert_equal [ nil, nil ], [ released.reload.external_id, released.source ]
    assert released.transaction.from_receipt?

    manual = @account.entries.create!(name: "Cafe", date: 3.days.ago.to_date, amount: 7, currency: "AUD", entryable: Transaction.new)
    attach_receipt(manual)
    booking = adapter.import_transaction(
      external_id: "up_cafe", amount: 7, currency: "AUD", date: manual.date, name: "CAFE", source: "up"
    )

    assert_equal manual.id, booking.id
  end

  test "a hold a scan attached its receipt to after the prune loaded it is released, not deleted" do
    hold = create_pending_entry("up_hold", true)
    written = false
    callback = lambda do |*, payload|
      next if written || !payload[:sql].match?(/\ASELECT "transactions"\.\* FROM "transactions" WHERE "transactions"\."id"/)

      written = true
      attach_receipt(Transaction.find(hold.entryable_id))
    end

    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      UpAccount::Transactions::Processor.new(@up_account).send(:prune_stale_pending_entries, [])
    end

    assert written
    assert_equal 0, result
    hold.reload
    assert_nil hold.external_id
    assert hold.transaction.from_receipt?
  end

  test "prunes malformed pending rows but keeps false and current rows" do
    malformed = create_pending_entry("up_malformed", "maybe")
    false_flag = create_pending_entry("up_false", "off")
    current = create_pending_entry("up_current", "maybe")

    pruned = UpAccount::Transactions::Processor.new(@up_account)
      .send(:prune_stale_pending_entries, [ current.external_id ])

    assert_equal 1, pruned
    assert_not Entry.exists?(malformed.id)
    assert Entry.exists?(false_flag.id)
    assert Entry.exists?(current.id)
  end

  private
    def create_pending_entry(external_id, pending)
      @account.entries.create!(
        name: external_id, date: 10.days.ago.to_date, amount: 10, currency: "AUD",
        source: "up", external_id: external_id,
        entryable: Transaction.new(extra: { "up" => { "pending" => pending } })
      )
    end
end
