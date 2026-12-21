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

  test "process dispatches holdings processor for an investment account" do
    @pluggy_account.stubs(:account_type).returns("investment")
    @pluggy_account.stubs(:raw_payload).returns("type" => "investment")
    @pluggy_account.stubs(:raw_holdings_payload).returns([ { "code" => "PETR4" } ])
    @pluggy_account.stubs(:raw_activities_payload).returns([])
    @pluggy_account.stubs(:current_balance).returns(5000.0)

    # Investment path re-anchors balance from holdings after import, so the
    # holdings relation must respond on the strict Account mock.
    stub_holdings_relation(sum: 5000.0)

    PluggyAccount::Investments::HoldingsProcessor.any_instance.expects(:process).once

    result = PluggyAccount::Processor.new(@pluggy_account).process
    assert result[:holdings]
  end

  test "movements read in full and imported in full move the investment window on" do
    @pluggy_account.update!(last_activities_sync: nil, activities_fetch_pending: true)
    @pluggy_account.stubs(:account_type).returns("investment")
    @pluggy_account.stubs(:raw_payload).returns("type" => "investment")
    @pluggy_account.stubs(:current_balance).returns(0)
    stub_holdings_relation(sum: 5000.0)
    @account.expects(:set_current_balance).with(5000.0, schedule_sync: false).returns(true)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:process)
    PluggyAccount::Investments::ActivitiesProcessor.any_instance.expects(:process).returns(trades: 2, skipped: 0, failed: 0)

    freeze_time do
      PluggyAccount::Processor.new(@pluggy_account).process

      assert_equal Time.current, @pluggy_account.reload.last_activities_sync
      assert_not @pluggy_account.activities_fetch_pending
    end
  end

  test "a snapshot whose read was cut short leaves the investment window where it was" do
    was = 3.days.ago.change(usec: 0)
    @pluggy_account.update!(last_activities_sync: was, activities_fetch_pending: false)
    @pluggy_account.stubs(:account_type).returns("investment")
    @pluggy_account.stubs(:raw_payload).returns("type" => "investment")
    @pluggy_account.stubs(:current_balance).returns(0)
    stub_holdings_relation(sum: 5000.0)
    @account.expects(:set_current_balance).with(5000.0, schedule_sync: false).returns(true)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:process)
    PluggyAccount::Investments::ActivitiesProcessor.any_instance.expects(:process).returns(trades: 2, skipped: 0, failed: 0)

    PluggyAccount::Processor.new(@pluggy_account).process

    assert_equal was, @pluggy_account.reload.last_activities_sync
  end

  test "an investment movement that fails to import is reported and the movements are read in full next time" do
    @pluggy_account.update!(last_activities_sync: 1.day.ago, activities_fetch_pending: true)
    @pluggy_account.stubs(:account_type).returns("investment")
    @pluggy_account.stubs(:raw_payload).returns("type" => "investment")
    @pluggy_account.stubs(:current_balance).returns(0)
    stub_holdings_relation(sum: 5000.0)
    @account.expects(:set_current_balance).with(5000.0, schedule_sync: false).returns(true)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:process)
    PluggyAccount::Investments::ActivitiesProcessor.any_instance.expects(:process).returns(trades: 2, skipped: 0, failed: 1)

    result = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
      result = PluggyAccount::Processor.new(@pluggy_account).process
    end

    assert result[:error].present?
    assert_nil @pluggy_account.reload.last_activities_sync
    assert_not @pluggy_account.activities_fetch_pending
  end

  # Regression: "investimento continua zerado". A Pluggy investment container —
  # especially the synthesized one the Importer builds when /accounts exposes no
  # investment-type row — reports balance 0, so the balance Pluggy exposes must
  # NOT anchor the linked Investment Account. The account's value comes from the
  # holdings just imported for Date.current; the processor must re-derive +
  # re-anchor from those, mirroring Coinbase's holdings-value fallback. Before
  # the fix the processor anchored to current_balance (0) first and never
  # re-anchored → account.balance = 0 and the holdings chart stayed flat.
  test "process anchors investment balance to holdings sum, not the container's zero balance" do
    @pluggy_account.stubs(:account_type).returns("investment")
    @pluggy_account.stubs(:raw_payload).returns("type" => "investment")
    @pluggy_account.stubs(:raw_holdings_payload).returns([ { "code" => "PETR4" } ])
    @pluggy_account.stubs(:raw_activities_payload).returns([])
    @pluggy_account.stubs(:current_balance).returns(0) # synthesized container
    @pluggy_account.stubs(:currency).returns("BRL")

    stub_holdings_relation(sum: 5000.0)

    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:process)

    # The synthetic investment container reports balance 0; the fix re-anchors the
    # linked Account from holdings just imported (sum 5000), with no brokerage
    # cash. `expects(...).with(...).once` verifies the EXACT call reached @account
    # (and pins balance-from-holdings vs the 0 container) without relying on a
    # block-capture stub, which Mocha 2.7.1 doesn't reliably delegate for kwargs.
    @account.expects(:assign_attributes).with(
      balance: 5000,
      cash_balance: 0,
      currency: "BRL"
    ).once

    result = PluggyAccount::Processor.new(@pluggy_account).process

    assert result[:holdings]
  end

  # Regression: provider-scope the investment-balance holdings sum. An Account can
  # carry holdings from multiple providers (or manual entries) when a Pluggy link is
  # added to an account that already had holdings; summing ALL of them for the date
  # would double-count the non-Pluggy value into the balance. The fix scopes the sum
  # to THIS provider's holdings (account_provider_id), mirroring HoldingsProcessor's
  # own provider scoping at l61. Here the unscoped sum (8000) would book another
  # provider's 3000 into this Pluggy account's balance; the fixed, provider-scoped
  # sum is 5000 — `expects(...).with(balance: 5000)` fails under the old unscoped path.
  test "process scopes investment balance to this provider's holdings only" do
    @pluggy_account.stubs(:account_type).returns("investment")
    @pluggy_account.stubs(:raw_payload).returns("type" => "investment")
    @pluggy_account.stubs(:raw_holdings_payload).returns([ { "code" => "PETR4" } ])
    @pluggy_account.stubs(:raw_activities_payload).returns([])
    @pluggy_account.stubs(:current_balance).returns(0)
    @pluggy_account.stubs(:currency).returns("BRL")
    @pluggy_account.stubs(:account_provider).returns(OpenStruct.new(id: 42))

    stub_provider_scoped_holdings_relation(provider_scoped_sum: 5000, unscoped_sum: 8000)

    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:process)

    @account.expects(:assign_attributes).with(
      balance: 5000,
      cash_balance: 0,
      currency: "BRL"
    ).once

    result = PluggyAccount::Processor.new(@pluggy_account).process

    assert result[:holdings]
  end

  test "a position that fails to import leaves the last valuation in place" do
    stub_investment_container
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:process).returns(1)
    @account.expects(:assign_attributes).never
    @account.expects(:set_current_balance).never

    result = PluggyAccount::Processor.new(@pluggy_account).process

    assert result[:error].present?
  end

  test "positions in another currency are converted to the currency the balance is saved in" do
    stub_investment_container
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:process).returns(0)
    stub_holdings([ stub(amount: 1000, currency: "BRL"), stub(amount: 200, currency: "USD") ])
    ExchangeRate.expects(:find_or_fetch_rate).with(from: "USD", to: "BRL", date: Date.current).returns(OpenStruct.new(rate: 5))
    @account.expects(:assign_attributes).with(balance: 2000, cash_balance: 0, currency: "BRL").once
    @account.expects(:set_current_balance).with(2000, schedule_sync: false).once

    assert PluggyAccount::Processor.new(@pluggy_account).process[:holdings]
  end

  test "a position with no exchange rate leaves the last valuation in place" do
    stub_investment_container
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:process).returns(0)
    stub_holdings([ stub(amount: 1000, currency: "BRL"), stub(amount: 200, currency: "USD") ])
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    @account.expects(:assign_attributes).never
    @account.expects(:set_current_balance).never

    result = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
      result = PluggyAccount::Processor.new(@pluggy_account).process
    end
    assert_equal I18n.t("pluggy_items.errors.investments_unconvertible", currency: "BRL"), result[:error]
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

    def stub_investment_container
      @pluggy_account.stubs(:account_type).returns("investment")
      @pluggy_account.stubs(:raw_payload).returns("type" => "investment")
      PluggyAccount::Investments::ActivitiesProcessor.any_instance.stubs(:process).returns(trades: 0, skipped: 0, failed: 0)
      PluggyAccount::Investments::FixedIncomePricer.any_instance.stubs(:price)
    end

    def stub_holdings(holdings)
      holdings_relation = stub("HoldingsRelation")
      holdings_relation.stubs(:where).with(date: Date.current).returns(holdings_relation)
      holdings_relation.stubs(:to_a).returns(holdings)
      @account.stubs(:holdings).returns(holdings_relation)
    end

    def card_row(id, amount, date, billPostDate: nil)
      row = { "id" => id, "amount" => amount, "date" => date, "currencyCode" => "BRL", "status" => "POSTED" }
      row["creditCardMetadata"] = { "billPostDate" => billPostDate } if billPostDate
      row
    end

    # Stubs the chain `account.holdings.where(date: Date.current).sum(:amount)`
    # on the strict Account mock so the investment balance re-anchor can run.
    def stub_holdings_relation(sum:)
      holdings_relation = stub("HoldingsRelation")
      holdings_relation.stubs(:where).with(date: Date.current).returns(holdings_relation)
      holdings_relation.stubs(:to_a).returns([ stub(amount: sum, currency: "BRL") ])
      @account.stubs(:holdings).returns(holdings_relation)
    end

    # Two-level holdings chain for the provider-scoped balance path:
    # `account.holdings.where(date: Date.current)` → date_scoped, then
    # `date_scoped.where(account_provider_id: <id>)` → provider_scoped, then
    # `.to_a` summed. The UNscoped sum on date_scoped returns `unscoped_sum` so a
    # regression that drops the provider scope would book `unscoped_sum` (8000) into
    # the balance — the test's `expects(balance: provider_scoped_sum)` then fails,
    # which is the regression signal.
    def stub_provider_scoped_holdings_relation(provider_scoped_sum:, unscoped_sum:)
      date_scoped = stub("DateScopedHoldings")
      provider_scoped = stub("ProviderScopedHoldings")
      date_scoped.stubs(:where).with(account_provider_id: 42).returns(provider_scoped)
      date_scoped.stubs(:to_a).returns([ stub(amount: unscoped_sum, currency: "BRL") ])
      provider_scoped.stubs(:to_a).returns([ stub(amount: provider_scoped_sum, currency: "BRL") ])
      holdings_relation = stub("HoldingsRelation")
      holdings_relation.stubs(:where).with(date: Date.current).returns(date_scoped)
      @account.stubs(:holdings).returns(holdings_relation)
    end
end
