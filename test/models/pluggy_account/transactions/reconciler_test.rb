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

  test "a suggested transfer match does not keep the stale leg" do
    stale = pluggy_entry("old-id", Date.new(2026, 12, 6))
    payment = @account.family.accounts.create!(name: "Conta", balance: 0, currency: "USD", accountable: Depository.new)
      .entries.create!(name: "Pagamento de fatura", date: Date.new(2026, 12, 6), amount: 50, currency: "USD", entryable: Transaction.new)
    transfer = Transfer.create!(inflow_transaction: stale.entryable, outflow_transaction: payment.entryable, status: "pending")

    assert_equal 1, reconcile
    assert_not Transfer.exists?(transfer.id)
    assert Entry.exists?(payment.id)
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

    def pluggy_entry(external_id, date)
      @account.entries.create!(name: "Pagamento recebido", date: date, amount: -50, currency: "USD", source: "pluggy",
                               external_id: external_id, entryable: Transaction.new)
    end
end
