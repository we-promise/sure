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


  test "a receipt a vanished hold claimed waits for its booking instead of being deleted" do
    receipt = create_pending_entry("up_hold", true)
    receipt.transaction.update!(extra: receipt.transaction.extra.merge("receipt" => { "scan_id" => SecureRandom.uuid }))

    pruned = UpAccount::Transactions::Processor.new(@up_account).send(:prune_stale_pending_entries, [])

    assert_equal 0, pruned
    receipt.reload
    assert_equal [ nil, nil ], [ receipt.external_id, receipt.source ]
    assert_not receipt.transaction.pending?
    assert receipt.transaction.from_receipt?
  end

  test "a split receipt's parts stop being pending when the hold that claimed it vanishes, and after its booking" do
    receipt = @account.entries.create!(
      name: "Corner Grocer", date: 2.days.ago.to_date, amount: 50, currency: "AUD",
      entryable: Transaction.new(extra: { "receipt" => { "status" => "completed" } })
    )
    ReceiptScan.create!(family: @family, user: users(:empty), account: @account, status: :completed, linked_transaction: receipt.transaction)
    receipt.split!([ { name: "Food", amount: 30, category_id: nil }, { name: "Soap", amount: 20, category_id: nil } ])
    adapter = Account::ProviderImportAdapter.new(@account)
    adapter.import_transaction(external_id: "up_hold", amount: 50, currency: "AUD", date: 1.day.ago.to_date,
                               name: "CORNER GROCER", source: "up", extra: { "up" => { "pending" => true } })
    assert_equal receipt.id, @account.entries.find_by(external_id: "up_hold").id
    assert receipt.reload.child_entries.all? { _1.transaction.reload.pending? }

    UpAccount::Transactions::Processor.new(@up_account).send(:prune_stale_pending_entries, [])

    assert receipt.reload.child_entries.none? { _1.transaction.reload.pending? }
    assert_equal 2, Entry.excluding_pending.where(parent_entry_id: receipt.id).count

    booked = adapter.import_transaction(external_id: "up_booked", amount: 50, currency: "AUD", date: Date.current,
                                        name: "CORNER GROCER", source: "up", extra: { "up" => { "pending" => false } })

    assert_equal receipt.id, booked.id
    assert_equal 2, Entry.excluding_pending.where(parent_entry_id: receipt.id).count
  end

  test "a receipt a sync booked after the prune read it keeps its booking" do
    receipt = create_pending_entry("up_hold", true)
    receipt.transaction.update!(extra: receipt.transaction.extra.merge("receipt" => { "scan_id" => SecureRandom.uuid }))
    stale = Entry.includes(:entryable).find(receipt.id)
    receipt.update!(external_id: "up_booked")
    receipt.transaction.update!(extra: { "receipt" => receipt.transaction.extra["receipt"], "up" => { "pending" => false } })

    assert_not stale.release_receipt_claim!("up")

    receipt.reload
    assert_equal [ "up_booked", "up" ], [ receipt.external_id, receipt.source ]
    assert_equal({ "pending" => false }, receipt.transaction.extra["up"])
  end
  test "a hold a scan attached its receipt to after the prune loaded it is released, not deleted" do
    hold = create_pending_entry("up_hold", true)
    written = false
    callback = lambda do |*, payload|
      next if written || !payload[:sql].match?(/\ASELECT "transactions"\.\* FROM "transactions" WHERE "transactions"\."id"/)

      written = true
      Transaction.where(id: hold.entryable_id).update_all(extra: { "up" => { "pending" => true }, "receipt" => { "status" => "completed" } })
    end

    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      UpAccount::Transactions::Processor.new(@up_account).send(:prune_stale_pending_entries, [])
    end

    assert written
    assert_equal(0, result)
    hold.reload
    assert_nil hold.external_id
    assert hold.transaction.from_receipt?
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
