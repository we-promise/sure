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

  test "an account with nothing stored reads its default history again" do
    link(@everyday, :depository)
    @everyday.update!(raw_transactions_payload: [])
    @item.stubs(:last_synced_at).returns(Time.current)

    expect_transactions_since(90.days.ago.to_date)
    import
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
