# frozen_string_literal: true

require "test_helper"

class OpenfeedItem::ImporterTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @item = openfeed_items(:one)
    @everyday = openfeed_accounts(:everyday)
    @home_loan = openfeed_accounts(:home_loan)
    @everyday.update!(created_at: 2.days.ago)
    @home_loan.update!(created_at: 1.day.ago)

    @provider = mock
    @provider.stubs(:list_accounts).returns([ listed("acc_everyday"), listed("acc_loan") ])
    @provider.stubs(:get_balance).returns({ "currency" => "AUD" })
    @provider.stubs(:get_transactions).returns([])
    @provider.stubs(:get_account_detail).returns({})
  end

  test "stores the accounts openfeed lists" do
    @item.openfeed_accounts.destroy_all
    @provider.stubs(:list_accounts).returns([
      listed("a1", "displayName" => "Spending", "providerName" => "ANZ"),
      listed("a2", "displayName" => "Car Loan", "providerName" => "Great Southern Bank")
    ])

    assert_equal({ success: true, accounts_failed: 0, transactions_failed: 0, balances_failed: 0 }, import)

    assert_equal [ [ "Car Loan", "Great Southern Bank" ], [ "Spending", "ANZ" ] ],
                 @item.openfeed_accounts.reload.pluck(:name, :provider).sort
  end

  test "an account that cannot be stored does not stop the others" do
    @provider.stubs(:list_accounts).returns([ listed("acc_everyday", "displayName" => nil), listed("acc_loan", "displayName" => "Mortgage") ])

    assert_difference -> { debug_logs.count }, 1 do
      assert_equal({ success: false, accounts_failed: 1, transactions_failed: 0, balances_failed: 0 }, import)
    end

    assert_equal "Everyday", @everyday.reload.name
    assert_equal "Mortgage", @home_loan.reload.name
  end

  test "a new account that cannot be stored leaves the connection usable" do
    @provider.stubs(:list_accounts).returns([ listed("acc_bad", "displayName" => nil), listed("acc_good") ])

    assert_equal 1, import[:accounts_failed]

    @item.update!(pending_account_setup: true)
    assert_equal %w[acc_good], @item.openfeed_accounts.reload.pluck(:account_id)
    assert_equal "ANZ", debug_logs.sole.metadata["bank"]
  end

  test "a refused sign-in is reported as itself after an account that cannot be stored" do
    @provider.stubs(:list_accounts).returns([ listed("acc_bad", "displayName" => nil), listed("acc_good") ])
    @provider.stubs(:get_balance).raises(Provider::Openfeed::AuthenticationError.new("refused", :unauthorized))

    assert_raises(Provider::Openfeed::AuthenticationError) { import }

    assert @item.reload.requires_update?
  end

  test "refreshes every account's balance" do
    stub_balance("acc_everyday", "currentBalance" => "10.50", "availableBalance" => "9.25")
    stub_balance("acc_loan", "currentBalance" => "-399000.00", "availableBalance" => "0")
    fetched_at = Time.utc(2026, 6, 30, 12)

    import(fetched_at: fetched_at)

    assert_equal [ 10.5, 9.25 ], @everyday.reload.values_at(:current_balance, :available_balance)
    assert_equal [ -399_000, 0 ], @home_loan.reload.values_at(:current_balance, :available_balance)
    assert_equal [ fetched_at, fetched_at ], [ @everyday, @home_loan ].map(&:balance_fetched_at)
  end

  test "requests no balance for an account skipped in setup unless it was linked later" do
    @everyday.update!(ignored: true)
    @home_loan.update!(ignored: true)
    link(@home_loan, :loan)
    @provider.expects(:get_balance).with("acc_everyday").never
    @provider.expects(:get_balance).with("acc_loan").once.returns({ "currency" => "AUD" })

    import
  end

  test "keeps the stored balance when the bank has no live one" do
    @provider.stubs(:get_balance).with("acc_everyday").raises(Provider::Openfeed::BalanceUnavailableError.new("none", :balance_unavailable))
    sync = Sync.create!(syncable: @item)

    assert_no_changes -> { @everyday.reload.values_at(:current_balance, :balance_fetched_at) } do
      assert_no_difference -> { debug_logs.count } do
        assert_equal({ success: true, accounts_failed: 0, transactions_failed: 0, balances_failed: 0 }, import(sync: sync, fetched_at: 1.day.from_now))
      end
    end

    assert_equal 0, sync.reload.sync_stats["balances_failed"]
  end

  test "a failing balance does not stop the other accounts" do
    @provider.stubs(:get_balance).with("acc_everyday").raises(Provider::Openfeed::Error.new("boom"))
    stub_balance("acc_loan", "currentBalance" => "-399000.00")
    sync = Sync.create!(syncable: @item)

    assert_no_changes -> { @everyday.reload.values_at(:current_balance, :balance_fetched_at) } do
      assert_difference -> { debug_logs.count }, 1 do
        assert_equal({ success: false, accounts_failed: 0, transactions_failed: 0, balances_failed: 1 }, import(sync: sync, fetched_at: 1.day.from_now))
      end
    end

    assert_equal(-399_000, @home_loan.reload.current_balance)
    assert_equal 1, sync.reload.sync_stats["balances_failed"]
  end

  test "a balance that cannot be read counts as failed and the transactions still import" do
    link(@everyday, :depository)
    stub_balance("acc_everyday", "currentBalance" => "NaN")
    @provider.stubs(:get_transactions).returns([ { "transactionId" => "t1" } ])
    sync = Sync.create!(syncable: @item)

    assert_no_changes -> { @everyday.reload.values_at(:current_balance, :balance_fetched_at, :currency) } do
      assert_equal({ success: false, accounts_failed: 0, transactions_failed: 0, balances_failed: 1 }, import(sync: sync, fetched_at: 1.day.from_now))
    end

    assert_equal 1, sync.reload.sync_stats["balances_failed"]
    assert_equal "warn", debug_logs.sole.level
    assert_equal %w[t1], stored_ids
  end

  test "imports transactions only for linked accounts" do
    link(@everyday, :depository)
    @provider.expects(:get_transactions).with(has_entry(account_id: "acc_everyday")).once.returns([ { "transactionId" => "t1" } ])

    import

    assert_equal [ { "transactionId" => "t1" } ], @everyday.reload.raw_transactions_payload
  end

  test "an account linked while the balances are fetched has its transactions imported" do
    @provider.stubs(:get_balance).with { |id| id == "acc_everyday" && link(@everyday, :depository) }.returns({ "currency" => "AUD" })
    @provider.stubs(:get_transactions).with(has_entry(account_id: "acc_everyday")).returns([ { "transactionId" => "t1" } ])

    import

    assert_equal [ { "transactionId" => "t1" } ], @everyday.reload.raw_transactions_payload
  end

  test "the first import reads 90 days of history" do
    link(@everyday, :depository)

    travel_to Time.utc(2026, 6, 30, 12) do
      expect_transactions_since(Date.new(2026, 4, 1))
      import
    end
  end

  test "the first import counts from the sync's start by the connection's calendar" do
    link(@everyday, :depository)
    @item.family.update!(timezone: nil)

    expect_transactions_since(Date.new(2026, 4, 2))
    import(fetched_at: Time.utc(2026, 6, 30, 14))
  end

  test "the first import honours the chosen start date" do
    link(@everyday, :depository)
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15))

    expect_transactions_since(Date.new(2026, 1, 15))
    import
  end

  test "later imports reread the last week" do
    link(@everyday, :depository)
    import_entry(:depository)
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15), raw_transactions_payload: [ { transactionId: "t1" } ])
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))

    expect_transactions_since(Date.new(2026, 6, 13))
    import
  end

  test "the weekly reread stops at the chosen start date" do
    link(@everyday, :depository)
    import_entry(:depository)
    @everyday.update!(sync_start_date: Date.new(2026, 6, 18), raw_transactions_payload: [ { transactionId: "t1", transactionDate: "2026-06-20" } ])
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))

    expect_transactions_since(Date.new(2026, 6, 18))
    import
  end

  test "a gap since the newest stored transaction is read again" do
    link(@everyday, :depository)
    import_entry(:depository)
    @everyday.update!(raw_transactions_payload: [
      { transactionId: "t1", postedDateTime: "2026-05-01T10:00:00Z" }, { transactionId: "t2", transactionDate: "2026-05-20" }
    ])
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))

    expect_transactions_since(Date.new(2026, 5, 13))
    import
  end

  test "a future-dated transaction does not move the start date forward" do
    link(@everyday, :depository)
    import_entry(:depository)
    @everyday.update!(raw_transactions_payload: [ { transactionId: "t1", valueDate: "2026-07-15" } ])
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))

    expect_transactions_since(Date.new(2026, 6, 13))
    import
  end

  test "an account linked again starts from the beginning" do
    link(@everyday, :depository)
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15), raw_transactions_payload: [ { transactionId: "t1", transactionDate: "2026-06-19" } ])
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))

    expect_transactions_since(Date.new(2026, 1, 15))
    import
  end

  test "an account moved to one that holds another account's entries starts from the beginning" do
    travel_to(1.day.ago) { import_entry(:depository) }
    link(@everyday, :depository)
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15), raw_transactions_payload: [ { transactionId: "t1", transactionDate: "2026-06-19" } ])
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))

    expect_transactions_since(Date.new(2026, 1, 15))
    import
  end

  test "an account linked again keeps its whole history after a failed fetch" do
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15), raw_transactions_payload: [ dated_row("last_week", "2026-06-19") ])
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))
    link(@everyday, :depository)
    @provider.stubs(:get_transactions).raises(Provider::Openfeed::RateLimitError.new("busy", :rate_limited))

    import
    assert_no_difference(-> { imported_ids(:depository).size }) { @item.process_accounts }

    @provider.expects(:get_transactions).with(account_id: "acc_everyday", oldest_date: Date.new(2026, 1, 15)).once
      .returns([ dated_row("oldest", "2026-01-15"), dated_row("last_week", "2026-06-19") ])
    import
    @item.process_accounts

    assert_equal %w[openfeed_last_week openfeed_oldest], imported_ids(:depository)
  end

  test "a first import that was interrupted loses nothing" do
    link(@everyday, :depository)
    link(@home_loan, :loan)
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15))
    rows = [ dated_row("oldest", "2026-01-15"), dated_row("newest", "2026-06-19") ]
    @provider.expects(:get_transactions).with(account_id: "acc_everyday", oldest_date: Date.new(2026, 1, 15)).twice.returns(rows)
    @provider.stubs(:get_transactions).with(has_entry(account_id: "acc_loan"))
      .raises(Provider::Openfeed::CreditsExhaustedError.new("credits", :credits_exhausted))
    assert_raises(Provider::Openfeed::CreditsExhaustedError) { import }

    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))
    @provider.stubs(:get_transactions).with(has_entry(account_id: "acc_loan")).returns([])
    import
    @item.process_accounts

    assert_equal %w[openfeed_newest openfeed_oldest], imported_ids(:depository)
  end

  test "an interrupted import keeps every stored row" do
    link(@everyday, :depository)
    import_entry(:depository)
    link(@home_loan, :loan)
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))
    @provider.stubs(:get_transactions).with(has_entry(account_id: "acc_everyday")).returns([
      { "transactionId" => "oldest", "transactionDate" => "2026-04-01" },
      { "transactionId" => "newest", "transactionDate" => "2026-06-20" }
    ])
    @provider.stubs(:get_transactions).with(has_entry(account_id: "acc_loan"))
      .raises(Provider::Openfeed::CreditsExhaustedError.new("credits", :credits_exhausted))
    assert_raises(Provider::Openfeed::CreditsExhaustedError) { import }

    @provider.expects(:get_transactions).with(account_id: "acc_everyday", oldest_date: Date.new(2026, 6, 13)).once
      .returns([ { "transactionId" => "later", "transactionDate" => "2026-06-21" } ])
    @provider.stubs(:get_transactions).with(has_entry(account_id: "acc_loan")).returns([])
    import

    assert_equal %w[later newest oldest], @everyday.reload.raw_transactions_payload.pluck("transactionId").sort
  end

  test "a re-fetched transaction replaces the stored copy" do
    link(@everyday, :depository)
    import_entry(:depository)
    @item.stubs(:last_synced_at).returns(Time.current)
    @everyday.update!(raw_transactions_payload: [
      { transactionId: "t1", description: "old" }, { transactionId: "t0", description: "kept" }
    ])
    @provider.stubs(:get_transactions).returns([ { "transactionId" => "t1", "description" => "new" } ])

    import

    assert_equal({ "t0" => "kept", "t1" => "new" },
                 @everyday.reload.raw_transactions_payload.to_h { |row| row.values_at("transactionId", "description") })
    assert_equal 2, @everyday.raw_transactions_payload.size
  end

  test "keeps every fetched row without an id, and none from an earlier fetch" do
    store_rows(dated_row("t1", "2026-06-18"), dated_row(nil, "2026-06-18"), dated_row("", "2026-06-18"))
    fetched = [ dated_row(nil, "2026-06-19"), dated_row(nil, "2026-06-20"), dated_row("", "2026-06-20") ]
    @provider.stubs(:get_transactions).returns(fetched)

    2.times do
      import
      assert_equal [ dated_row("t1", "2026-06-18"), *fetched ], @everyday.reload.raw_transactions_payload
    end
  end

  test "drops a stored pending row the bank no longer lists" do
    store_rows(pending_row("p", "2026-06-19"), dated_row("t1", "2026-06-18"))
    @provider.stubs(:get_transactions).returns([ dated_row("q", "2026-06-20") ])

    import

    assert_equal %w[t1 q], stored_ids
  end

  test "drops stored pending rows even when the fetch is empty" do
    store_rows(pending_row("p", "2026-06-19"), dated_row("t1", "2026-06-18"))

    2.times do
      expect_transactions_since(Date.new(2026, 6, 11))
      import
      assert_equal %w[t1], stored_ids
    end
  end

  test "an account whose only rows were pending reads the whole first-import window" do
    store_rows(pending_row("p", "2026-06-19"))
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15))

    2.times do
      expect_transactions_since(Date.new(2026, 1, 15))
      import
      assert_empty stored_ids
    end
  end

  test "an account with only pending rows misses nothing after a long run of failed fetches" do
    store_rows(pending_row("p", "2026-06-19"))
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15))
    fail_fetch
    import
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 7, 20, 12))

    expect_transactions_since(Date.new(2026, 1, 15))
    import
  end

  test "a reset account reads its whole history after a failed fetch even when entries were imported" do
    store_rows
    @everyday.update!(sync_start_date: Date.new(2026, 1, 15))
    fail_fetch
    import

    expect_transactions_since(Date.new(2026, 1, 15))
    import
  end

  test "pending entries are kept when the transaction fetch failed" do
    link(@everyday, :depository)
    @provider.stubs(:get_transactions).returns([ pending_row("p", Date.current.iso8601) ])
    sync
    fail_fetch

    [ nil, Time.current ].each do |last_synced_at|
      @item.stubs(:last_synced_at).returns(last_synced_at)
      sync
      assert_equal %w[openfeed_p], imported_ids(:depository), last_synced_at.inspect
    end
  end

  test "pending entries from an earlier connection are kept until a fetch succeeds" do
    link(@everyday, :depository)
    create_transaction(account: accounts(:depository), source: "openfeed", external_id: "openfeed_p")
      .transaction.update!(extra: { "openfeed" => { "pending" => true } })

    fail_fetch
    [ nil, [], [ dated_row("t1", "2026-06-18") ], [ pending_row("q", "2026-06-18") ] ].each do |stored|
      @everyday.update!(raw_transactions_payload: stored)
      sync
      assert_equal %w[openfeed_p], imported_ids(:depository), stored.inspect
    end

    @provider.stubs(:get_transactions).returns([])
    sync
    assert_empty imported_ids(:depository)
  end

  test "keeps a pending row the bank still lists" do
    store_rows(pending_row("p", "2026-06-19"))
    @provider.stubs(:get_transactions).returns([ pending_row("p", "2026-06-19") ])

    import

    assert_equal %w[p], stored_ids
  end

  test "does not store pending rows when the setting is off" do
    Setting.stubs(:syncs_include_pending).returns(false)
    store_rows(pending_row("before", "2026-06-19"))
    @provider.stubs(:get_transactions).returns([ pending_row("p", "2026-06-20"), dated_row("t1", "2026-06-20") ])

    import

    assert_equal %w[t1], stored_ids
  end

  test "pending entries from before the setting was switched off are removed" do
    link(@everyday, :depository)
    @item.stubs(:last_synced_at).returns(Time.current)
    @provider.stubs(:get_transactions).returns([ pending_row("p", Date.current.iso8601) ])
    sync
    assert imported("p").transaction.pending?
    Setting.stubs(:syncs_include_pending).returns(false)

    sync

    assert_empty imported_ids(:depository)
  end

  test "a pending row does not move the next start date" do
    store_rows(pending_row("p", "2026-06-20"), dated_row("t1", "2026-06-10"))

    expect_transactions_since(Date.new(2026, 6, 3))
    import
  end

  test "a long hold is read from its own date and kept" do
    hold, recent = import_long_hold

    expect_transactions_since(10.days.ago.to_date, returns: [ hold, recent ])
    sync

    assert_equal %w[openfeed_hold openfeed_recent], imported_ids(:depository)
    assert imported("hold").transaction.pending?
  end

  test "a long hold's posted version on the original day takes over its entry" do
    _hold, recent = import_long_hold
    entry = imported("hold")

    expect_transactions_since(10.days.ago.to_date, returns: [ dated_row("posted", 10.days.ago.to_date.iso8601), recent ])
    sync

    assert_equal %w[openfeed_posted openfeed_recent], imported_ids(:depository)
    assert_equal entry, imported("posted")
    assert_not imported("posted").transaction.pending?
  end

  test "a long hold's posted version on a later day replaces its entry" do
    _hold, recent = import_long_hold
    @provider.stubs(:get_transactions).returns([ dated_row("posted", Date.current.iso8601), recent ])

    2.times do
      sync
      assert_equal %w[openfeed_posted openfeed_recent], imported_ids(:depository)
      assert_not imported("posted").transaction.pending?
    end
  end

  test "a hold older than the chosen start date does not read past it" do
    store_rows(pending_row("hold", "2026-05-01"), dated_row("t1", "2026-06-19"))
    @everyday.update!(sync_start_date: Date.new(2026, 5, 20))

    expect_transactions_since(Date.new(2026, 5, 20))
    import
  end

  test "a hold older than the default history is kept when nothing posted is stored" do
    hold = import_old_hold

    expect_transactions_since(120.days.ago.to_date, returns: [ hold ])
    sync

    assert_equal %w[openfeed_hold], imported_ids(:depository)
    assert imported("hold").transaction.pending?
  end

  test "a hold does not read past the chosen start date when nothing posted is stored" do
    import_old_hold
    @everyday.update!(sync_start_date: 100.days.ago.to_date)

    expect_transactions_since(100.days.ago.to_date)
    import
  end

  test "an account with nothing stored reads its default history again" do
    link(@everyday, :depository)
    @everyday.update!(raw_transactions_payload: [])
    @item.stubs(:last_synced_at).returns(Time.current)

    expect_transactions_since(Date.new(2026, 4, 1))
    import(fetched_at: Time.utc(2026, 6, 30, 12))
  end

  test "a hold stops moving the start date once the setting is off" do
    Setting.stubs(:syncs_include_pending).returns(false)
    store_rows(pending_row("hold", "2026-05-01"), dated_row("t1", "2026-06-19"))
    import

    expect_transactions_since(Date.new(2026, 6, 12))
    import
  end

  test "a second sync after a pending posts creates no ghost" do
    link(@everyday, :depository)
    @item.stubs(:last_synced_at).returns(Time.current)
    today = Date.current.iso8601

    @provider.stubs(:get_transactions).returns([ pending_row("p", today) ])
    sync
    assert imported("p").transaction.pending?

    @provider.stubs(:get_transactions).returns([ dated_row("q", today) ])
    2.times do
      sync
      assert_equal %w[openfeed_q], imported_ids(:depository)
      assert_not imported("q").transaction.pending?
    end
  end

  test "fetches loan details for linked loans only" do
    link(@everyday, :depository)
    link(@home_loan, :loan)
    fetched_at = Time.utc(2026, 6, 30, 12)
    detail = { "lendingRates" => [ { "rate" => "0.066" } ], "loan" => { "loanEndDate" => "2050-01-01" } }
    @provider.expects(:get_account_detail).with("acc_loan").once.returns(detail.merge("accountId" => "acc_loan"))

    import(fetched_at: fetched_at)

    assert_equal detail, @home_loan.reload.raw_account_details_payload
    assert_equal fetched_at, @home_loan.account_details_fetched_at
  end

  test "a failing loan detail call leaves the rest of the import" do
    link(@home_loan, :loan)
    @provider.stubs(:get_transactions).returns([ { "transactionId" => "t1" } ])
    @provider.stubs(:get_account_detail).raises(Provider::Openfeed::Error.new("boom"))

    assert_difference -> { debug_logs.count }, 1 do
      assert import[:success]
    end

    assert_equal [ { "transactionId" => "t1" } ], @home_loan.reload.raw_transactions_payload
    assert_nil @home_loan.account_details_fetched_at
  end

  test "drops an unlinked account openfeed no longer lists" do
    link(@everyday, :depository)
    @item.openfeed_accounts.create!(account_id: "acc_skipped", name: "Skipped", currency: "AUD", ignored: true)
    @provider.stubs(:list_accounts).returns([ listed("acc_new") ])

    import

    assert_equal %w[acc_everyday acc_new], @item.openfeed_accounts.reload.pluck(:account_id).sort
  end

  test "an unlisted account linked while it was being dropped is kept" do
    link(@home_loan, :loan)
    @provider.stubs(:list_accounts).returns([ listed("acc_everyday") ])
    OpenfeedAccount.stubs(:without_linked).returns(OpenfeedAccount.where(id: @home_loan.id))

    assert_no_difference([ "OpenfeedAccount.count", "AccountProvider.count" ]) { import }
  end

  test "a listing that names no account drops none" do
    [ [], [ listed(nil) ] ].each do |listing|
      @provider.stubs(:list_accounts).returns(listing)

      assert_no_difference(-> { @item.openfeed_accounts.count }) { import }
    end
  end

  test "an account that cannot be dropped does not stop the import" do
    @provider.stubs(:list_accounts).returns([ listed("acc_everyday") ])
    stub_balance("acc_everyday", "currentBalance" => "10")
    OpenfeedAccount.any_instance.stubs(:destroy).raises(ActiveRecord::StatementInvalid.new("boom"))

    assert_difference -> { debug_logs.count }, 1 do
      assert import[:success]
    end

    assert_equal 10, @everyday.reload.current_balance
  end

  test "requests nothing for a linked account openfeed no longer lists" do
    link(@home_loan, :loan)
    rows, detail = [ { "transactionId" => "t1" } ], { "accountId" => "acc_loan" }
    @home_loan.update!(raw_transactions_payload: rows, raw_account_details_payload: detail)
    @provider.stubs(:list_accounts).returns([ listed("acc_everyday") ])
    @provider.expects(:get_balance).with("acc_loan").never
    @provider.expects(:get_transactions).never
    @provider.expects(:get_account_detail).never

    assert import[:success]

    @home_loan.reload
    assert_equal [ -400_000, rows, detail ],
                 @home_loan.values_at(:current_balance, :raw_transactions_payload, :raw_account_details_payload)
  end

  test "a disabled account is left alone" do
    link(@everyday, :depository)
    link(@home_loan, :loan)
    @everyday.update!(raw_transactions_payload: [ dated_row("t1", "2026-06-19") ])
    linked = [ accounts(:depository), accounts(:loan) ]
    linked.each(&:disable!)
    @provider.expects(:get_balance).never
    @provider.expects(:get_transactions).never
    @provider.expects(:get_account_detail).never

    [ %w[acc_everyday acc_loan], %w[acc_everyday] ].each do |listing|
      @provider.stubs(:list_accounts).returns(listing.map { |id| listed(id) })
      sync_record = Sync.create!(syncable: @item)

      assert_no_changes -> { linked.map { |account| [ account.reload.attributes, account.entries.count ] } } do
        assert import(sync: sync_record)[:success]
        assert_empty @item.process_accounts
      end
      assert_equal 0, sync_record.reload.sync_stats["accounts_not_listed"], listing.inspect
    end
  end

  test "an account enabled again is read from a week before its newest stored transaction" do
    store_rows(dated_row("t1", "2026-06-19"))
    accounts(:depository).disable!
    @item.stubs(:last_synced_at).returns(Time.utc(2026, 12, 20, 12))
    @provider.stubs(:get_transactions).returns([ dated_row("too_early", "2026-12-20") ])
    sync
    accounts(:depository).enable!

    expect_transactions_since(Date.new(2026, 6, 12), returns: [ dated_row("missed", "2026-07-01") ])
    sync

    assert_equal %w[openfeed_imported openfeed_missed openfeed_t1], imported_ids(:depository)
  end

  test "counts a failed transaction fetch" do
    link(@everyday, :depository)
    @provider.stubs(:get_transactions).raises(Provider::Openfeed::Error.new("boom"))

    assert_difference -> { debug_logs.count }, 1 do
      assert_equal({ success: false, accounts_failed: 0, transactions_failed: 1, balances_failed: 0 }, import)
    end
  end

  test "stops at once when the grant is revoked" do
    link(@everyday, :depository)
    link(@home_loan, :loan)
    import_entry(:depository)
    @item.stubs(:last_synced_at).returns(Time.current)
    @everyday.update!(raw_transactions_payload: [ { transactionId: "t1" } ])
    @provider.expects(:get_transactions).with(has_entry(account_id: "acc_everyday")).once
      .raises(Provider::Openfeed::GrantRequiredError.new("revoked", :grant_required))
    @provider.expects(:get_transactions).with(has_entry(account_id: "acc_loan")).never
    @provider.expects(:get_account_detail).never

    assert_raises(Provider::Openfeed::GrantRequiredError) { import }

    assert @item.reload.requires_update?
    assert_equal [ { "transactionId" => "t1" } ], @everyday.reload.raw_transactions_payload
  end

  test "stops when credits run out without asking for sign-in" do
    link(@everyday, :depository)
    @provider.expects(:get_balance).once.raises(Provider::Openfeed::CreditsExhaustedError.new("credits", :credits_exhausted))
    @provider.expects(:get_transactions).never

    assert_raises(Provider::Openfeed::CreditsExhaustedError) { import }

    assert @item.reload.good?
  end

  private
    def import(**options)
      OpenfeedItem::Importer.new(@item, openfeed_provider: @provider, **options).import
    end

    def sync
      import
      @item.process_accounts
    end

    def fail_fetch
      @provider.stubs(:get_transactions).raises(Provider::Openfeed::RateLimitError.new("busy", :rate_limited))
    end

    def listed(account_id, **attributes)
      { "accountId" => account_id, "displayName" => account_id, "providerName" => "ANZ" }.merge(attributes)
    end

    def link(openfeed_account, account)
      AccountProvider.create!(account: accounts(account), provider: openfeed_account)
    end

    def import_entry(account)
      create_transaction(account: accounts(account), source: "openfeed", external_id: "openfeed_imported")
    end

    def dated_row(id, date)
      { "transactionId" => id, "amount" => "-10.00", "transactionDate" => date }
    end

    def pending_row(id, date)
      dated_row(id, date).merge("status" => "PENDING")
    end

    # Rows left by an earlier import of a linked account, last synced on 20 June
    def store_rows(*rows)
      link(@everyday, :depository)
      import_entry(:depository)
      @everyday.update!(raw_transactions_payload: rows)
      @item.stubs(:last_synced_at).returns(Time.utc(2026, 6, 20, 12))
    end

    # Returns the only row a sync has just imported: a hold from before the default history
    def import_old_hold
      link(@everyday, :depository)
      @item.stubs(:last_synced_at).returns(Time.current)
      hold = pending_row("hold", 120.days.ago.to_date.iso8601)
      @provider.stubs(:get_transactions).returns([ hold ])
      sync
      hold
    end

    # Returns the rows a sync has just imported: a hold and a newer posted transaction
    def import_long_hold
      link(@everyday, :depository)
      @item.stubs(:last_synced_at).returns(Time.current)
      rows = [ pending_row("hold", 10.days.ago.to_date.iso8601), dated_row("recent", Date.current.iso8601).merge("amount" => "-20.00") ]
      @provider.stubs(:get_transactions).returns(rows)
      sync
      rows
    end

    def stored_ids
      @everyday.reload.raw_transactions_payload.pluck("transactionId")
    end

    def imported(id)
      accounts(:depository).entries.find_by!(source: "openfeed", external_id: "openfeed_#{id}")
    end

    def imported_ids(account)
      accounts(account).entries.where(source: "openfeed").order(:external_id).pluck(:external_id)
    end

    def stub_balance(account_id, **balance)
      @provider.stubs(:get_balance).with(account_id).returns({ "currency" => "AUD" }.merge(balance))
    end

    def expect_transactions_since(date, returns: [])
      @provider.expects(:get_transactions).with(account_id: "acc_everyday", oldest_date: date).once.returns(returns)
    end

    def debug_logs
      DebugLogEntry.where(provider_key: "openfeed", source: "OpenfeedItem::Importer")
    end
end
