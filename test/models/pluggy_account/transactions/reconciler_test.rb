require "test_helper"

class PluggyAccount::Transactions::ReconcilerTest < ActiveSupport::TestCase
  setup do
    @pluggy_account = pluggy_accounts(:one)
    @account = accounts(:depository)
    AccountProvider.create!(account: @account, provider: @pluggy_account)
    @pluggy_account.reload
    @pluggy_account.update!(raw_transactions_payload: [
      { "id" => "kept", "date" => "2026-11-01T12:00:00.000Z", "amount" => 10 },
      { "id" => "reissued", "date" => "2026-12-07T00:20:41.680Z", "amount" => -50 }
    ])
  end

  test "a Pluggy transaction Pluggy no longer reports inside the window is removed and logged" do
    stale = pluggy_entry("old-id", Date.new(2026, 12, 6))
    reported = pluggy_entry("kept", Date.new(2026, 11, 1))

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy", level: "info").count }, +1 do
      assert_equal 1, reconcile
    end

    assert_not Entry.exists?(stale.id)
    assert Entry.exists?(reported.id)
  end

  test "one sync removes no more than the cap and leaves the rest for the next" do
    stale = (1..7).map { |day| pluggy_entry("old-#{day}", Date.new(2026, 12, day)) }

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy", level: "warn").count }, +1 do
      assert_equal PluggyAccount::Transactions::Reconciler::REMOVAL_CAP_MINIMUM, reconcile
    end
    assert_equal 2, stale.count { |entry| Entry.exists?(entry.id) }

    assert_equal 2, reconcile
  end

  test "a suggested transfer match does not keep the stale leg" do
    stale = pluggy_entry("old-id", Date.new(2026, 12, 6))
    payment = @account.family.accounts.create!(name: "Conta", balance: 0, currency: "USD", accountable: Depository.new)
      .entries.create!(name: "Pagamento de fatura", date: Date.new(2026, 12, 6), amount: 50, currency: "USD", entryable: Transaction.new)
    transfer = Transfer.create!(inflow_transaction: stale.entryable, outflow_transaction: payment.entryable, status: "pending")

    assert_equal 1, reconcile
    assert_not Transfer.exists?(transfer.id)
    assert Entry.exists?(payment.id)
  end

  test "a transfer on the stale leg is locked before the transaction" do
    stale = pluggy_entry("old-id", Date.new(2026, 12, 6))
    payment = @account.family.accounts.create!(name: "Conta", balance: 0, currency: "USD", accountable: Depository.new)
      .entries.create!(name: "Pagamento de fatura", date: Date.new(2026, 12, 6), amount: 50, currency: "USD", entryable: Transaction.new)
    Transfer.create!(inflow_transaction: stale.entryable, outflow_transaction: payment.entryable, status: "pending")

    locks = []
    record = ->(*, payload) { locks << payload[:sql][/FROM "(\w+)"/, 1] if payload[:sql].include?("FOR UPDATE") }
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { reconcile }

    assert_equal %w[transfers transactions entries], locks.first(3)
  end

  test "an entry the user worked on is kept and logged" do
    edited = [
      pluggy_entry("noted", Date.new(2026, 12, 2)).tap { |e| e.update!(notes: "Reembolso") },
      pluggy_entry("modified", Date.new(2026, 12, 3)).tap { |e| e.update!(user_modified: true) },
      pluggy_entry("categorized", Date.new(2026, 12, 4)).tap { |e| e.entryable.lock_attr!(:category_id) }
    ]

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy", level: "warn").count }, +3 do
      assert_equal 0, reconcile
    end
    assert edited.all? { |e| Entry.exists?(e.id) }
  end

  test "a receipt, an entry-level edit or a category the user chose keeps the entry" do
    receipt = pluggy_entry("receipt", Date.new(2026, 12, 2))
    receipt.entryable.attachments.attach(io: file_fixture("profile_image.png").open, filename: "recibo.png", content_type: "image/png")
    renamed = pluggy_entry("renamed", Date.new(2026, 12, 3)).tap { |e| e.lock_attr!(:name) }
    categorized = pluggy_entry("user-category", Date.new(2026, 12, 4))
    categorized.entryable.update!(category: categories(:food_and_drink))
    categorized.entryable.lock_attr!(:category_id)

    assert_equal 0, reconcile
    assert [ receipt, renamed, categorized ].all? { |e| Entry.exists?(e.id) }
  end

  test "a category or merchant an automatic categorizer set and locked does not keep the entry" do
    ai = pluggy_entry("ai-category", Date.new(2026, 12, 4))
    ai.entryable.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "ai")
    ai.entryable.lock_attr!(:category_id)
    merchant = pluggy_entry("ai-merchant", Date.new(2026, 12, 5))
    merchant.entryable.enrich_attribute(:merchant_id, merchants(:netflix).id, source: "ai")
    merchant.entryable.lock_attr!(:merchant_id)

    assert_equal 2, reconcile
    assert_not Entry.exists?(ai.id)
    assert_not Entry.exists?(merchant.id)
  end

  test "an AI category the user then changed is the user's" do
    entry = pluggy_entry("changed", Date.new(2026, 12, 4))
    entry.entryable.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "ai")
    entry.entryable.lock_attr!(:category_id)
    entry.entryable.update!(category: categories(:income))

    assert_equal 0, reconcile
    assert Entry.exists?(entry.id)
  end

  test "an edit saved after the candidates were listed is seen before the delete" do
    entry = pluggy_entry("old-id", Date.new(2026, 12, 6))
    listed = Entry.find(entry.id)
    Entry.where(id: entry.id).update_all(notes: "Conferido")

    assert_not PluggyAccount::Transactions::Reconciler.new(@pluggy_account.reload).send(:remove_unless_worked_on, listed)
    assert Entry.exists?(entry.id)
  end

  test "an installment booked inside the window that Pluggy dates before it is kept" do
    moved = pluggy_entry("installment-6", Date.new(2026, 12, 5), provider_date: Date.new(2026, 7, 5))
    undated = pluggy_entry("no-date", Date.new(2026, 12, 6), provider_date: nil)

    assert_equal 0, reconcile
    assert [ moved, undated ].all? { |e| Entry.exists?(e.id) }
  end

  test "an entry a statement reconciled is kept and logged" do
    reconciled = pluggy_entry("old-id", Date.new(2026, 12, 6))
    reconciled.update_columns(reconciled_at: Time.current)

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy", level: "warn").count }, +1 do
      assert_equal 0, reconcile
    end
    assert Entry.exists?(reconciled.id)
  end

  test "nothing outside the window, from another source or with an empty snapshot is removed" do
    before_window = pluggy_entry("older", Date.new(2026, 10, 1))
    on_first_day = pluggy_entry("same-day", Date.new(2026, 11, 1))
    manual = @account.entries.create!(name: "Manual", date: Date.new(2026, 12, 6), amount: 5, currency: "USD", entryable: Transaction.new)

    assert_equal 0, reconcile
    assert [ before_window, on_first_day, manual ].all? { |e| Entry.exists?(e.id) }

    stale = pluggy_entry("old-id", Date.new(2026, 12, 6))
    @pluggy_account.update!(raw_transactions_payload: [])
    assert_equal 0, reconcile
    assert Entry.exists?(stale.id)
  end

  private
    def reconcile
      PluggyAccount::Transactions::Reconciler.new(@pluggy_account.reload).reconcile
    end

    # `provider_date` is the day Pluggy dates the row on, which the processor
    # records; nil leaves it out.
    def pluggy_entry(external_id, date, provider_date: date)
      extra = { "pluggy" => { "id" => external_id, "date" => provider_date&.iso8601 }.compact }
      @account.entries.create!(name: "Pagamento recebido", date: date, amount: -50, currency: "USD", source: "pluggy",
                               external_id: external_id, entryable: Transaction.new(extra: extra))
    end
end
