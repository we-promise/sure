require "test_helper"

class CoinstatsItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @coinstats_item = CoinstatsItem.create!(
      family: @family,
      name: "Test CoinStats Connection",
      api_key: "test_api_key_123"
    )
    @syncer = CoinstatsItem::Syncer.new(@coinstats_item)
  end

  test "perform_sync imports data from coinstats api" do
    mock_sync = mock("sync")
    mock_sync.stubs(:respond_to?).with(:status_text).returns(true)
    mock_sync.stubs(:respond_to?).with(:sync_stats).returns(true)
    mock_sync.stubs(:sync_stats).returns({})
    mock_sync.stubs(:window_start_date).returns(nil)
    mock_sync.stubs(:window_end_date).returns(nil)
    mock_sync.expects(:update!).at_least_once

    @coinstats_item.expects(:import_latest_coinstats_data).once

    @syncer.perform_sync(mock_sync)
  end

  test "perform_sync updates pending_account_setup when unlinked accounts exist" do
    # Create an unlinked coinstats account (no AccountProvider)
    @coinstats_item.coinstats_accounts.create!(
      name: "Unlinked Wallet",
      currency: "USD"
    )

    mock_sync = mock("sync")
    mock_sync.stubs(:respond_to?).with(:status_text).returns(true)
    mock_sync.stubs(:respond_to?).with(:sync_stats).returns(true)
    mock_sync.stubs(:sync_stats).returns({})
    mock_sync.stubs(:window_start_date).returns(nil)
    mock_sync.stubs(:window_end_date).returns(nil)
    mock_sync.expects(:update!).at_least_once

    @coinstats_item.expects(:import_latest_coinstats_data).once

    @syncer.perform_sync(mock_sync)

    assert @coinstats_item.reload.pending_account_setup?
  end

  test "perform_sync clears pending_account_setup when all accounts linked" do
    @coinstats_item.update!(pending_account_setup: true)

    # Create a linked coinstats account
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Test Crypto",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Linked Wallet",
      currency: "USD"
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    mock_sync = mock("sync")
    mock_sync.stubs(:respond_to?).with(:status_text).returns(true)
    mock_sync.stubs(:respond_to?).with(:sync_stats).returns(true)
    mock_sync.stubs(:sync_stats).returns({})
    mock_sync.stubs(:window_start_date).returns(nil)
    mock_sync.stubs(:window_end_date).returns(nil)
    mock_sync.expects(:update!).at_least_once

    @coinstats_item.expects(:import_latest_coinstats_data).once
    @coinstats_item.expects(:process_accounts).once
    @coinstats_item.expects(:schedule_account_syncs).once

    @syncer.perform_sync(mock_sync)

    refute @coinstats_item.reload.pending_account_setup?
  end

  test "perform_sync processes accounts when linked accounts exist" do
    # Create a linked coinstats account
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Test Crypto",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Linked Wallet",
      currency: "USD"
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    mock_sync = mock("sync")
    mock_sync.stubs(:respond_to?).with(:status_text).returns(true)
    mock_sync.stubs(:respond_to?).with(:sync_stats).returns(true)
    mock_sync.stubs(:sync_stats).returns({})
    mock_sync.stubs(:window_start_date).returns(nil)
    mock_sync.stubs(:window_end_date).returns(nil)
    mock_sync.expects(:update!).at_least_once

    @coinstats_item.expects(:import_latest_coinstats_data).once
    @coinstats_item.expects(:process_accounts).once
    @coinstats_item.expects(:schedule_account_syncs).with(
      parent_sync: mock_sync,
      window_start_date: nil,
      window_end_date: nil
    ).once

    @syncer.perform_sync(mock_sync)
  end

  test "perform_sync skips processing when no linked accounts" do
    mock_sync = mock("sync")
    mock_sync.stubs(:respond_to?).with(:status_text).returns(true)
    mock_sync.stubs(:respond_to?).with(:sync_stats).returns(true)
    mock_sync.stubs(:sync_stats).returns({})
    mock_sync.stubs(:window_start_date).returns(nil)
    mock_sync.stubs(:window_end_date).returns(nil)
    mock_sync.expects(:update!).at_least_once

    @coinstats_item.expects(:import_latest_coinstats_data).once
    @coinstats_item.expects(:process_accounts).never
    @coinstats_item.expects(:schedule_account_syncs).never

    @syncer.perform_sync(mock_sync)
  end

  test "perform_sync records sync stats" do
    # Create one linked and one unlinked account
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Test Crypto",
      balance: 1000,
      currency: "USD"
    )
    linked_account = @coinstats_item.coinstats_accounts.create!(
      name: "Linked Wallet",
      currency: "USD"
    )
    AccountProvider.create!(account: account, provider: linked_account)

    @coinstats_item.coinstats_accounts.create!(
      name: "Unlinked Wallet",
      currency: "USD"
    )

    recorded_stats = nil
    mock_sync = mock("sync")
    mock_sync.stubs(:respond_to?).with(:status_text).returns(true)
    mock_sync.stubs(:respond_to?).with(:sync_stats).returns(true)
    mock_sync.stubs(:sync_stats).returns({})
    mock_sync.stubs(:window_start_date).returns(nil)
    mock_sync.stubs(:window_end_date).returns(nil)
    mock_sync.expects(:update!).at_least_once.with do |args|
      recorded_stats = args[:sync_stats] if args.key?(:sync_stats)
      true
    end

    @coinstats_item.expects(:import_latest_coinstats_data).once
    @coinstats_item.expects(:process_accounts).once
    @coinstats_item.expects(:schedule_account_syncs).once

    @syncer.perform_sync(mock_sync)

    assert_equal 2, recorded_stats["total_accounts"]
    assert_equal 1, recorded_stats["linked_accounts"]
    assert_equal 1, recorded_stats["unlinked_accounts"]
  end

  test "perform_post_sync is a no-op" do
    # Just ensure it doesn't raise
    assert_nothing_raised do
      @syncer.perform_post_sync
    end
  end

  test "perform_sync keeps data quality stats collected earlier in the sync" do
    crypto = Crypto.create!
    account = @family.accounts.create!(accountable: crypto, name: "Test Crypto", balance: 1000, currency: "USD")
    linked_account = @coinstats_item.coinstats_accounts.create!(name: "Linked Wallet", currency: "USD")
    AccountProvider.create!(account: account, provider: linked_account)

    sync = Sync.create!(syncable: @coinstats_item)
    @coinstats_item.expects(:import_latest_coinstats_data).once
    @coinstats_item.expects(:process_accounts).once
    @coinstats_item.expects(:schedule_account_syncs).once

    @syncer.perform_sync(sync)

    stats = sync.reload.sync_stats
    assert_equal 1, stats["total_accounts"]
    assert_equal 1, stats["data_warnings"]
    assert stats["data_quality_details"].present?
  end

  test "perform_sync raises when the final sync stats write fails" do
    mock_sync = mock("sync")
    mock_sync.stubs(:respond_to?).with(:status_text).returns(true)
    mock_sync.stubs(:respond_to?).with(:sync_stats).returns(true)
    mock_sync.stubs(:sync_stats).returns({})
    mock_sync.stubs(:update!).with { |args| !args.key?(:sync_stats) }
    mock_sync.stubs(:update!).with { |args| args.key?(:sync_stats) }.raises(ActiveRecord::RecordInvalid)

    @coinstats_item.expects(:import_latest_coinstats_data).once

    assert_raises(ActiveRecord::RecordInvalid) do
      @syncer.perform_sync(mock_sync)
    end
  end

  test "perform_sync reports DeFi and wallet refresh failures in health stats" do
    sync = Sync.create!(syncable: @coinstats_item)
    @coinstats_item.expects(:import_latest_coinstats_data).returns(
      success: false, wallet_fetch_failed: true, defi_failed_wallets: [ "ethereum:0x1234...abcd" ]
    )

    @syncer.perform_sync(sync)

    stats = sync.reload.sync_stats
    assert_equal 2, stats["total_errors"]
    assert_equal %w[coinstats_wallet_sync defi_sync], stats["errors"].map { |e| e["category"] }
    assert_match "ethereum:0x1234...abcd", stats["errors"].last["message"]
  end

  test "perform_sync reports wallets whose transactions could not be refreshed" do
    sync = Sync.create!(syncable: @coinstats_item)
    @coinstats_item.expects(:import_latest_coinstats_data).returns(
      success: false, defi_failed_wallets: [], transactions_failed_wallets: [ "ethereum:0x1234...abcd" ]
    )

    @syncer.perform_sync(sync)

    error = sync.reload.sync_stats["errors"].sole
    assert_equal "coinstats_transaction_sync", error["category"]
    assert_match "ethereum:0x1234...abcd", error["message"]
  end

  test "perform_sync reports a DeFi refresh whose wallets are unknown as one error" do
    sync = Sync.create!(syncable: @coinstats_item)
    @coinstats_item.expects(:import_latest_coinstats_data).returns(
      success: false, defi_refresh_failed: true, defi_failed_wallets: []
    )

    @syncer.perform_sync(sync)

    stats = sync.reload.sync_stats
    assert_equal 1, stats["total_errors"]
    assert_equal I18n.t("provider_warnings.coinstats_defi_refresh_failed_all"), stats["errors"].first["message"]
  end

  test "perform_sync records zero errors after a successful import" do
    sync = Sync.create!(syncable: @coinstats_item)
    @coinstats_item.expects(:import_latest_coinstats_data).returns(success: true, defi_failed_wallets: [])

    @syncer.perform_sync(sync)

    assert_equal 0, sync.reload.sync_stats["total_errors"]
  end

  test "a wallet's past balances follow what it held and what that was worth" do
    coinstats_account = stub_ether_wallet
    # What an earlier version imported for one of the transactions
    coinstats_account.account.entries.create!(
      entryable: Transaction.new, external_id: "coinstats_0x5", source: "coinstats", name: "Received ETH", date: 5.days.ago.to_date, amount: -800, currency: "USD"
    )

    2.times { sync_wallet_coin(coinstats_account) }

    assert_equal({ 6 => 0, 5 => 200, 4 => 400, 3 => 420, 2 => 560, 1 => 700, 0 => 840 }, balances_by_days_ago(coinstats_account))
  end

  # The chart fills the days before the wallet was linked. Each later day keeps the price the
  # wallet was read at.
  test "a wallet's balance on the days after it was linked follows the price of each day" do
    coinstats_account = stub_ether_wallet
    sync_wallet_coin(coinstats_account)
    Provider::Coinstats.any_instance.expects(:get_coin_chart).never

    [ 700, 650 ].each.with_index(1) do |price, days|
      travel days.days do
        stub_ether_balance(price: price)
        sync_wallet_coin(coinstats_account)
      end
    end

    travel 2.days do
      assert_equal [ 840, 980, 910 ], balances_by_days_ago(coinstats_account).values_at(2, 1, 0)
    end
  end

  test "a coin whose symbol has another coin's prices is valued at its own" do
    coinstats_account = stub_ether_wallet
    other_coins = Security.create!(ticker: "CRYPTO:ETH", offline: true)
    7.downto(0) { |days| other_coins.prices.create!(date: days.days.ago.to_date, price: 5, currency: "USD") }

    2.times { sync_wallet_coin(coinstats_account) }

    assert_equal({ 6 => 0, 5 => 200, 4 => 400, 3 => 420, 2 => 560, 1 => 700, 0 => 840 }, balances_by_days_ago(coinstats_account))

    travel 1.day do
      # The account can be synced before the day's first import.
      sync_account(coinstats_account)
      sync_wallet_coin(coinstats_account)

      holding = coinstats_account.account.holdings.find_by!(date: Date.current)
      assert_equal [ "CRYPTO:ETH:ETHEREUM", 600, coinstats_account.account_provider.id ], [ holding.security.ticker, holding.price, holding.account_provider_id ]
      assert_equal [ 840, 840 ], balances_by_days_ago(coinstats_account).values_at(1, 0)
    end
  end

  private
    def create_wallet_coin(coin_id, symbol)
      account = @family.accounts.create!(accountable: Crypto.new, name: symbol, balance: 0, cash_balance: 0, currency: "USD")
      @coinstats_item.coinstats_accounts.create!(
        name: symbol, currency: "USD", account_id: coin_id, wallet_address: "0x123abc",
        raw_payload: { address: "0x123abc", blockchain: "ethereum", coinId: coin_id, symbol: symbol }
      ).tap { |coinstats_account| AccountProvider.create!(account: account, provider: coinstats_account) }
    end

    # 2 ETH received five days ago and 0.5 sent, for a fee of 0.1, three days ago. ETH went
    # up by $100 a day and is at $600 now.
    def stub_ether_wallet
      day = ->(days) { days.days.ago.utc.change(hour: 9) }
      movement = ->(type, count, fee, days) do
        {
          type: type, date: day.call(days).iso8601, hash: { id: "0x#{days}" }, address: "0x123abc", connectionId: "ethereum",
          coinData: { count: count, symbol: "ETH", currentValue: count.abs * 400 },
          fee: ({ coin: { id: "ethereum", symbol: "ETH" }, count: fee, totalWorth: fee * 300 } if fee),
          transactions: [ { action: type, items: [ { coin: { id: "ethereum", symbol: "ETH" }, count: count, totalWorth: count.abs * 100 * (6 - days) } ] } ]
        }
      end
      stub_coinstats(
        "/wallet/balances" => ether_balance(price: 600),
        "/wallet/transactions" => { meta: { page: 1, limit: 200 }, result: [ movement.call("Sent", -0.5, 0.1, 3), movement.call("Received", 2, nil, 5) ] },
        "/wallet/defi" => { protocols: [] },
        "/wallet/status" => { status: "synced" },
        "/wallet/pl" => { result: [] },
        "/coins/ethereum/charts" => 7.downto(0).map { |days| [ day.call(days).to_i, 100 * (6 - days), 0.05, 1 ] }
      )
      create_wallet_coin("ethereum", "ETH")
    end

    def ether_balance(price:)
      [ { blockchain: "ethereum", connectionId: "ethereum", address: "0x123abc", balances: [ { coinId: "ethereum", name: "Ethereum", symbol: "ETH", amount: 1.4, price: price } ] } ]
    end

    def stub_ether_balance(price:)
      response = Struct.new(:code, :body, :headers).new(200, ether_balance(price: price).to_json, {})
      Provider::Coinstats.stubs(:get).with { |url, *| url.end_with?("/wallet/balances") }.returns(response)
    end

    def sync_wallet_coin(coinstats_account)
      @syncer.perform_sync(@coinstats_item.syncs.create!)
      sync_account(coinstats_account)
    end

    def sync_account(coinstats_account)
      account = Account.find(coinstats_account.account.id)
      Account::Syncer.new(account).perform_sync(account.syncs.create!)
    end

    def balances_by_days_ago(coinstats_account)
      coinstats_account.account.balances.order(:date).to_h { |balance| [ (Date.current - balance.date).to_i, balance.end_balance ] }
    end

    def stub_coinstats(bodies)
      Provider::Coinstats.any_instance.stubs(:min_request_interval).returns(0)
      Account.any_instance.stubs(:sync_later)
      CoinstatsItem::Importer.any_instance.stubs(:sleep)
      response = Struct.new(:code, :body, :headers)
      Provider::Coinstats.stubs(:patch).returns(response.new(200, { status: "syncing" }.to_json, {}))
      bodies.each do |path, body|
        Provider::Coinstats.stubs(:get).with { |url, *| url.end_with?(path) }.returns(response.new(200, body.to_json, {}))
      end
    end
end
