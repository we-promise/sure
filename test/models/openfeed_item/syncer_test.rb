# frozen_string_literal: true

require "test_helper"

class OpenfeedItem::SyncerTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @item = openfeed_items(:one)
    @syncer = OpenfeedItem::Syncer.new(@item)
  end

  test "dates what it finds by the family's calendar" do
    @item.family.update!(timezone: "Australia/Sydney")

    assert_processes_as_of Date.new(2026, 3, 11), at: Time.utc(2026, 3, 10, 20)
  end

  test "dates what it finds by Sydney's calendar when the family has no zone" do
    @item.family.update!(timezone: nil)

    assert_processes_as_of Date.new(2026, 3, 11), at: Time.utc(2026, 3, 10, 20)
  end

  test "a sign-in failure is a credentials error" do
    Sentry.stubs(:capture_exception)
    @item.stubs(:import_latest_openfeed_data).raises(Provider::Openfeed::AuthenticationError.new("refused", :unauthorized))

    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @syncer.perform_sync(Sync.create!(syncable: @item)) }
    assert_equal I18n.t("openfeed_items.syncer.credentials_invalid"), error.message

    @item.stubs(:import_latest_openfeed_data).raises(Provider::Openfeed::ServerError.new("down", :server_error))

    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @syncer.perform_sync(Sync.create!(syncable: @item)) }
    assert_equal I18n.t("openfeed_items.syncer.failed"), error.message
  end

  test "used-up credits are named, not reported as a general failure" do
    Sentry.stubs(:capture_exception)
    @item.stubs(:import_latest_openfeed_data).raises(Provider::Openfeed::CreditsExhaustedError.new("openfeed answered 402", :credits_exhausted))

    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @syncer.perform_sync(Sync.create!(syncable: @item)) }

    assert_equal "Your openfeed credits have run out. Add more at openfeed.au to keep syncing.", error.message
  end

  test "a failed balance is reported without stopping the sync" do
    provider = mock
    provider.stubs(:list_accounts).returns([
      { "accountId" => "acc_everyday", "displayName" => "Everyday" }, { "accountId" => "acc_loan", "displayName" => "Home Loan" }
    ])
    provider.stubs(:get_balance).with("acc_everyday").raises(Provider::Openfeed::Error.new("boom"))
    provider.stubs(:get_balance).with("acc_loan").raises(Provider::Openfeed::BalanceUnavailableError.new("none", :balance_unavailable))
    @item.stubs(:openfeed_provider).returns(provider)
    sync = Sync.create!(syncable: @item)

    @syncer.perform_sync(sync)

    assert_equal [ { "message" => "Accounts whose balance could not be refreshed: 1", "category" => "balance_import_error" } ],
                 sync.reload.sync_stats["errors"]
  end

  test "an account with a failed transaction is reported and the others are processed" do
    everyday, home_loan = openfeed_accounts(:everyday, :home_loan)
    AccountProvider.create!(account: accounts(:depository), provider: everyday)
    AccountProvider.create!(account: accounts(:loan), provider: home_loan)
    everyday.update!(raw_transactions_payload: [ { transactionId: "bad", amount: "-1", transactionDate: "2026-03-09" } ])
    home_loan.update!(raw_transactions_payload: [ { transactionId: "good", amount: "-2", transactionDate: "2026-03-09" } ])
    # A row whose id already belongs to another kind of entry cannot be imported
    create_valuation(account: accounts(:depository), date: Date.new(2026, 3, 9), amount: 1).update!(source: "openfeed", external_id: "openfeed_bad")
    @item.stubs(:import_latest_openfeed_data).returns(success: true)
    sync = Sync.create!(syncable: @item)

    @syncer.perform_sync(sync)

    assert_equal [ { "message" => "1 openfeed account failed while processing.", "category" => "account_processing_error" } ],
                 sync.reload.sync_stats["errors"]
    assert accounts(:loan).entries.exists?(external_id: "openfeed_good")
    assert_equal [ 2500, 400_000 ], [ accounts(:depository), accounts(:loan) ].map { |account| account.reload.balance }
  end

  test "a linked account openfeed no longer lists is a data quality warning" do
    AccountProvider.create!(account: accounts(:depository), provider: openfeed_accounts(:everyday))
    AccountProvider.create!(account: accounts(:loan), provider: openfeed_accounts(:home_loan))
    provider = mock
    provider.stubs(get_balance: { "currency" => "AUD" }, get_transactions: [], get_account_detail: {})
    @item.stubs(:openfeed_provider).returns(provider)

    { %w[acc_everyday acc_loan] => nil, %w[acc_everyday] => 1, [] => 2 }.each do |listed, unlisted|
      provider.stubs(:list_accounts).returns(listed.map { |id| { "accountId" => id, "displayName" => id } })
      sync = Sync.create!(syncable: @item)

      @syncer.perform_sync(sync)

      stats = sync.reload.sync_stats
      assert_equal [ unlisted, 0 ], stats.values_at("data_warnings", "total_errors"), listed.inspect
      next if unlisted.nil?

      message = I18n.t("openfeed_items.syncer.accounts_not_listed", count: unlisted)
      assert_equal [ { "message" => message, "severity" => "warning" } ], stats["data_quality_details"]
    end
  end

  test "a failed loan detail fetch is a data quality warning" do
    AccountProvider.create!(account: accounts(:depository), provider: openfeed_accounts(:everyday))
    AccountProvider.create!(account: accounts(:loan), provider: openfeed_accounts(:home_loan))
    provider = mock
    provider.stubs(get_balance: { "currency" => "AUD" }, get_transactions: [])
    provider.stubs(:get_account_detail).raises(Provider::Openfeed::Error.new("boom"))
    @item.stubs(:openfeed_provider).returns(provider)

    not_listed = I18n.t("openfeed_items.syncer.accounts_not_listed", count: 1)
    details_failed = "Loans whose details could not be refreshed: 1"

    { %w[acc_everyday acc_loan] => [ details_failed ], %w[acc_loan] => [ not_listed, details_failed ] }.each do |listed, messages|
      provider.stubs(:list_accounts).returns(listed.map { |id| { "accountId" => id, "displayName" => id } })
      sync = Sync.create!(syncable: @item)

      @syncer.perform_sync(sync)

      stats = sync.reload.sync_stats
      assert_equal [ messages.size, 0 ], stats.values_at("data_warnings", "total_errors")
      assert_equal messages, stats["data_quality_details"].pluck("message")
    end
  end

  test "rows that cannot be read are a data quality warning only in the sync that fetched them" do
    everyday, home_loan = openfeed_accounts(:everyday, :home_loan)
    AccountProvider.create!(account: accounts(:depository), provider: everyday)
    AccountProvider.create!(account: accounts(:loan), provider: home_loan)
    good = { "transactionId" => "good", "amount" => "-1", "transactionDate" => "2026-03-09" }
    undated = good.except("transactionDate").merge("transactionId" => "undated")
    provider = mock
    provider.stubs(get_balance: { "currency" => "AUD" }, get_account_detail: {})
    provider.stubs(:list_accounts).returns(%w[acc_everyday acc_loan].map { |id| { "accountId" => id, "displayName" => id } })
    @item.stubs(openfeed_provider: provider, last_synced_at: Time.current)

    {
      [ [ good, undated ], [ good.except("transactionId"), good.merge("amount" => "n/a") ] ] => "3 openfeed transactions were skipped because they had no usable ID, amount or date.",
      [ [ good ], [ undated ] ] => "1 openfeed transaction was skipped because it had no usable ID, amount or date.",
      [ [ good ], [] ] => nil
    }.each do |(everyday_rows, loan_rows), message|
      provider.stubs(:get_transactions).with(has_entry(account_id: "acc_everyday")).returns(everyday_rows)
      provider.stubs(:get_transactions).with(has_entry(account_id: "acc_loan")).returns(loan_rows)
      sync = Sync.create!(syncable: @item)

      @syncer.perform_sync(sync)

      stats = sync.reload.sync_stats
      assert_equal 0, stats["total_errors"]
      assert_equal [ message ].compact, Array(stats["data_quality_details"]).pluck("message")
    end
    assert_includes everyday.reload.raw_transactions_payload, undated
  end

  test "an account skipped in setup is not awaiting it" do
    @item.stubs(:import_latest_openfeed_data).returns(success: true)
    @item.openfeed_accounts.update_all(ignored: true)

    @syncer.perform_sync(Sync.create!(syncable: @item))
    assert_not @item.reload.pending_account_setup?

    openfeed_accounts(:everyday).update!(ignored: false)
    @syncer.perform_sync(Sync.create!(syncable: @item))
    assert @item.reload.pending_account_setup?
  end

  private

    def assert_processes_as_of(date, at:)
      AccountProvider.create!(account: accounts(:depository), provider: openfeed_accounts(:everyday))
      sync = Sync.create!(syncable: @item)

      travel_to at do
        @item.expects(:import_latest_openfeed_data).with(sync: sync, fetched_at: at).returns(success: true)
        @item.expects(:process_accounts).with(as_of: date).returns([])

        @syncer.perform_sync(sync)
      end
    end
end
