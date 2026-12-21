# frozen_string_literal: true

require "test_helper"

# Tests PluggyAccount::Processor#process — the per-account dispatcher invoked by
# PluggyItem#process_accounts. Banking accounts delegate to the transactions
# processor; investment accounts delegate to the holdings processor. Balance is
# upserted in both branches. Mirrors the AkahuAccount::ProcessorTest pattern of
# stubbing current_account + child processors rather than wiring a full sync.
class PluggyAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @pluggy_account = pluggy_accounts(:one)

    # Stub the linked Sure account so balance upsert + broadcast stay isolated.
    @account = stub("Account",
                    id: 1,
                    accountable_type: "Depository",
                    currency: "USD",
                    update!: true,
                    entries: Entry.none,
                    assign_attributes: true,
                    save!: true,
                    set_current_balance: true,
                    broadcast_sync_complete: true)
    @pluggy_account.stubs(:current_account).returns(@account)
    @pluggy_account.stubs(:currency).returns("BRL")
    PluggyAccount::Transactions::Reconciler.any_instance.stubs(:reconcile).returns(0)
  end

  test "process dispatches banking transactions processor for a banking account" do
    @pluggy_account.stubs(:account_type).returns("checking")
    @pluggy_account.stubs(:raw_payload).returns("type" => "checking")
    @pluggy_account.stubs(:raw_transactions_payload).returns([ { "id" => "tx-1" } ])
    @pluggy_account.stubs(:current_balance).returns(100.0)

    PluggyAccount::Transactions::Processor.any_instance.expects(:process).once.returns(success: true, total: 1, imported: 1, failed: 0, errors: [])
    @account.expects(:set_current_balance).with(100.0, date: Date.current, schedule_sync: false, reuse_explained_anchor: true).returns(true)

    freeze_time do
      result = PluggyAccount::Processor.new(@pluggy_account).process
      assert result[:transactions]
      assert_equal Time.current, @pluggy_account.reload.transactions_synced_at
    end
  end

  test "a partly imported snapshot is reported, does not count as read and removes nothing" do
    @pluggy_account.stubs(:raw_transactions_payload).returns([ { "id" => "tx-1" }, { "id" => "tx-2" } ])
    @pluggy_account.stubs(:current_balance).returns(100.0)
    PluggyAccount::Transactions::Processor.any_instance.expects(:process)
      .returns(success: false, total: 2, imported: 1, failed: 1, errors: [ { index: 1, transaction_id: "tx-2", error: "boom" } ])
    PluggyAccount::Transactions::Reconciler.any_instance.expects(:reconcile).never
    # The balance is still anchored, but a standing anchor is not moved on the
    # strength of a ledger missing a row.
    @account.expects(:set_current_balance).with(100.0, has_entries(reuse_explained_anchor: false)).returns(true)

    result = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
      result = PluggyAccount::Processor.new(@pluggy_account).process
    end

    assert result[:error].present?
    assert_nil @pluggy_account.reload.transactions_synced_at
  end

  test "rows whose sign disagrees with their type are booked and reported" do
    @pluggy_account.stubs(:raw_transactions_payload).returns([ { "id" => "tx-1" } ])
    @pluggy_account.stubs(:current_balance).returns(100.0)
    PluggyAccount::Transactions::Processor.any_instance.expects(:process)
      .returns(success: true, total: 1, imported: 1, failed: 0, errors: [], sign_mismatch_ids: [ "tx-1" ])

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
      PluggyAccount::Processor.new(@pluggy_account).process
    end

    assert_equal [ "tx-1" ], DebugLogEntry.where(provider_key: "pluggy").last.metadata["transaction_ids"]
    assert @pluggy_account.reload.transactions_synced_at.present?
  end

  test "a closed card bill whose rows do not add up to its total is reported, and nothing else changes" do
    @pluggy_account.stubs(:raw_transactions_payload).returns([ { "id" => "tx-1" } ])
    @pluggy_account.stubs(:current_balance).returns(100.0)
    PluggyAccount::Transactions::Processor.any_instance.expects(:process).returns(success: true, total: 1, imported: 1, failed: 0, errors: [])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:bill_total_mismatches).returns([ { bill_id: "b-aug", due_date: "2026-08-10", difference: "0.5" } ])

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
      PluggyAccount::Processor.new(@pluggy_account).process
    end

    assert_equal "b-aug", DebugLogEntry.where(provider_key: "pluggy").last.metadata["bills"].first["bill_id"]
    assert @pluggy_account.reload.transactions_synced_at.present?
  end

  test "an account whose transactions could not be read imports nothing" do
    @pluggy_account.stubs(:raw_transactions_payload).returns(nil)
    @pluggy_account.stubs(:current_balance).returns(100.0)
    PluggyAccount::Transactions::Processor.any_instance.expects(:process).never

    PluggyAccount::Processor.new(@pluggy_account).process

    assert_nil @pluggy_account.reload.transactions_synced_at
  end

  # Pluggy reports a credit card's balance as the amount owed (positive), which
  # is already Sure's CreditCard convention.
  test "process keeps a credit card's owed balance positive" do
    card_account = stub("Account", id: 2, accountable_type: "CreditCard", currency: "BRL", entries: Entry.none, broadcast_sync_complete: true)
    card_account.expects(:assign_attributes).with(has_entries(balance: 1200.0, cash_balance: 1200.0))
    card_account.stubs(:save!).returns(true)
    card_account.expects(:set_current_balance).with(1200.0, date: Date.current, schedule_sync: false, reuse_explained_anchor: true)
    @pluggy_account.stubs(:current_account).returns(card_account)
    @pluggy_account.stubs(:account_type).returns("CREDIT")
    @pluggy_account.stubs(:raw_payload).returns("type" => "CREDIT")
    @pluggy_account.stubs(:raw_transactions_payload).returns([])
    @pluggy_account.stubs(:current_balance).returns(1200.0)
    Entry.stubs(:auto_exclude_stale_pending).returns(0)

    PluggyAccount::Processor.new(@pluggy_account).process
  end

  # Pluggy's card balance is the limit in use, which counts the installments
  # of the coming bills. Sure books those as scheduled entries and leaves them
  # out of today's balance, so the anchor is the balance less them.
  test "a card is anchored at its balance less the snapshot's upcoming rows" do
    travel_to Time.zone.local(2026, 6, 15, 12) do
      card_account = stub("Account", id: 2, accountable_type: "CreditCard", currency: "BRL", entries: Entry.none, broadcast_sync_complete: true)
      card_account.expects(:assign_attributes).with(has_entries(balance: 1140, cash_balance: 1140))
      card_account.stubs(:save!).returns(true)
      card_account.expects(:set_current_balance).with(1140, date: Date.new(2026, 6, 15), schedule_sync: false, reuse_explained_anchor: true)
      @pluggy_account.stubs(:current_account).returns(card_account)
      @pluggy_account.stubs(:account_type).returns("CREDIT")
      @pluggy_account.stubs(:raw_transactions_payload).returns([
        card_row("past", 100, "2026-06-10"),
        card_row("installment", 50, "2026-07-10", billPostDate: "2026-07-10"),
        card_row("refund", -20, "2026-07-10", billPostDate: "2026-07-10")
      ])
      @pluggy_account.stubs(:current_balance).returns(1170.0)
      PluggyAccount::Transactions::Processor.any_instance.stubs(:process).returns(success: true, total: 3, imported: 3, failed: 0, errors: [])
      Entry.stubs(:auto_exclude_stale_pending).returns(0)

      PluggyAccount::Processor.new(@pluggy_account).process
    end
  end

  # Without the rows, the installments in the balance are unknown, so an
  # anchor at the whole balance would be as wrong as the one standing.
  test "a card whose transactions could not be read keeps its anchor" do
    card_account = stub("Account", id: 2, accountable_type: "CreditCard", currency: "BRL", broadcast_sync_complete: true)
    card_account.expects(:assign_attributes).never
    card_account.expects(:set_current_balance).never
    @pluggy_account.stubs(:current_account).returns(card_account)
    @pluggy_account.stubs(:account_type).returns("CREDIT")
    @pluggy_account.stubs(:raw_transactions_payload).returns(nil)
    @pluggy_account.stubs(:current_balance).returns(1170.0)

    PluggyAccount::Processor.new(@pluggy_account).process
  end

  # A bank's balance is the money in the account now; a row dated ahead
  # (a scheduled bill payment) is not in it yet.
  test "a bank account is anchored at its whole balance despite rows dated ahead" do
    @pluggy_account.stubs(:account_type).returns("checking")
    @pluggy_account.stubs(:raw_transactions_payload).returns([ { "id" => "tx-1", "amount" => -80, "date" => 1.month.from_now.to_date.iso8601 } ])
    @pluggy_account.stubs(:current_balance).returns(100.0)
    PluggyAccount::Transactions::Processor.any_instance.stubs(:process).returns(success: true, total: 1, imported: 1, failed: 0, errors: [])

    @account.expects(:set_current_balance).with(100.0, has_entries(reuse_explained_anchor: true)).returns(true)

    PluggyAccount::Processor.new(@pluggy_account).process
  end

  test "a card's authorizations left pending are excluded after its transactions import" do
    card_account = stub("Account", id: 2, accountable_type: "CreditCard", currency: "BRL", entries: Entry.none, broadcast_sync_complete: true,
                                   assign_attributes: true, save!: true, set_current_balance: true)
    @pluggy_account.stubs(:current_account).returns(card_account)
    @pluggy_account.stubs(:account_type).returns("CREDIT")
    @pluggy_account.stubs(:raw_payload).returns("type" => "CREDIT")
    @pluggy_account.stubs(:raw_transactions_payload).returns([ { "id" => "tx-1" } ])
    @pluggy_account.stubs(:current_balance).returns(0)
    PluggyAccount::Transactions::Processor.any_instance.stubs(:process).returns(success: true, total: 1, imported: 1, failed: 0, errors: [])

    Entry.expects(:auto_exclude_stale_pending).with(account: card_account, days: 30, mark: true).returns(1)

    PluggyAccount::Processor.new(@pluggy_account).process
  end

  test "a bank account's pending transactions are left to the bank" do
    @pluggy_account.stubs(:account_type).returns("checking")
    @pluggy_account.stubs(:raw_payload).returns("type" => "checking")
    @pluggy_account.stubs(:raw_transactions_payload).returns([ { "id" => "tx-1" } ])
    @pluggy_account.stubs(:current_balance).returns(0)
    PluggyAccount::Transactions::Processor.any_instance.stubs(:process).returns(success: true, total: 1, imported: 1, failed: 0, errors: [])

    Entry.expects(:auto_exclude_stale_pending).never

    PluggyAccount::Processor.new(@pluggy_account).process
  end

  # An account linked by hand keeps its own currency until the first sync.
  test "the account takes Pluggy's currency before its rows are booked" do
    @pluggy_account.stubs(:raw_transactions_payload).returns([])
    booking = sequence("booking")
    @account.expects(:update!).with(currency: "BRL").in_sequence(booking)
    PluggyAccount::Transactions::Processor.any_instance.expects(:process).in_sequence(booking)
      .returns(success: true, total: 0, imported: 0, failed: 0, errors: [])

    PluggyAccount::Processor.new(@pluggy_account).process
  end

  test "process returns nil when no linked account" do
    @pluggy_account.stubs(:current_account).returns(nil)

    assert_nil PluggyAccount::Processor.new(@pluggy_account).process
  end

  test "process re-raises Pluggy authentication errors" do
    @pluggy_account.stubs(:account_type).returns("checking")
    @pluggy_account.stubs(:raw_payload).returns("type" => "checking")
    @pluggy_account.stubs(:raw_transactions_payload).returns([ { "id" => "tx-1" } ])
    @pluggy_account.stubs(:current_balance).returns(100.0)

    PluggyAccount::Transactions::Processor.any_instance.stubs(:process).raises(
      Provider::Pluggy::AuthenticationError.new("Invalid credentials", :unauthorized)
    )

    assert_raises(Provider::Pluggy::AuthenticationError) do
      PluggyAccount::Processor.new(@pluggy_account).process
    end
  end

  private

    def card_row(id, amount, date, billPostDate: nil)
      row = { "id" => id, "amount" => amount, "date" => date, "currencyCode" => "BRL", "status" => "POSTED" }
      row["creditCardMetadata"] = { "billPostDate" => billPostDate } if billPostDate
      row
    end
end
