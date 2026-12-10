require "test_helper"
require "support/bitcoin_wallet_test_helper"

class BitcoinWalletAccount::SyncLifecycleTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include BitcoinWalletTestHelper

  setup do
    @wallet = build_bitcoin_wallet(status: :preview, balance_sats: 20_000_000, last_synced_at: Time.current)
    manual_bitcoin_source(@wallet)
    @provider = FakeProvider.new
    @provider.fund(RECEIVE, 30_000_000)
    Provider::MempoolSpace.stubs(:new).returns(@provider)
  end

  test "a completed wallet read refreshes its provider connection" do
    OnchainWalletItem.any_instance.expects(:broadcast_sync_complete).once
    @wallet.syncs.create!.perform
  end

  test "discovery checkpoints are child syncs and keep the root incomplete" do
    BitcoinWalletAccount::Discovery.any_instance.stubs(:perform).returns(false, true)
    parent = @wallet.syncs.create!
    parent.perform
    assert parent.reload.syncing?
    continuation = parent.children.find_by!(syncable: @wallet)
    continuation.perform
    assert continuation.reload.completed?
    assert parent.reload.completed?
    assert @wallet.reload.status_preview?
  end

  test "a continuation reconciles a deposit missed by an earlier discovery checkpoint" do
    @wallet.bitcoin_wallet_sources.destroy_all
    source = @wallet.bitcoin_wallet_sources.create!(kind: "bip84", extended_public_key: ZPUB, receive_address: RECEIVE)
    stub_const(BitcoinWalletAccount::Discovery, :MAX_ADDRESSES, 22) do
      @provider.blocks = { "old" => { "height" => 100 }, "new" => { "height" => 101, "previousblockhash" => "old", "tx_count" => 1 } }
      @provider.block_transactions["new"] = [ bitcoin_transaction(outputs: [ [ CHANGE, 100 ] ]) ]
      @provider.stubs(:tip_hash).returns("old", "new")
      parent = @wallet.syncs.create!
      parent.perform
      assert_equal "old", source.reload.discovery.fetch("tip_hash")
      assert_includes @provider.reads, CHANGE
      @provider.fund(CHANGE, 100)
      sync = parent.children.find_by!(syncable: @wallet)
      assert_equal 20_000_000, @wallet.reload.balance_sats

      sync.perform
      sync.children.find_by!(syncable: @wallet).perform
      assert_equal 30_000_100, @wallet.reload.balance_sats
      assert parent.reload.completed?
      assert_equal 101, @wallet.baseline_block_height
    end
  end

  test "a continuation rereads unused addresses from earlier discovery jobs at the same tip" do
    @wallet.bitcoin_wallet_sources.destroy_all
    source = @wallet.bitcoin_wallet_sources.create!(kind: "bip84", extended_public_key: ZPUB, receive_address: RECEIVE)
    pending_address = source.public_key.address(0, 1)
    @provider.fund(source.public_key.address(0, 2), 100)

    stub_const(BitcoinWalletAccount::Discovery, :MAX_ADDRESSES, 22) do
      parent = @wallet.syncs.create!
      parent.perform
      assert_includes @provider.reads, pending_address
      assert_equal 20_000_000, @wallet.reload.balance_sats
      pending = bitcoin_transaction(confirmed: false, outputs: [ [ pending_address, 200 ] ])
      @provider.transactions[pending_address] = [ pending ]

      parent.children.find_by!(syncable: @wallet).perform

      assert parent.reload.completed?
      assert_equal 30_000_300, @wallet.reload.balance_sats
      assert @wallet.bitcoin_wallet_addresses.find_by!(address: pending_address).used?
    end
  end

  test "a reorg queues a delayed retry in the same sync tree" do
    @provider.blocks = { "old" => { "height" => 100 },
      "reorg" => { "height" => 101, "previousblockhash" => "different" } }
    @provider.stubs(:tip_hash).returns("old", "reorg", "reorg", "reorg")
    freeze_time do
      parent = @wallet.sync_later
      perform_enqueued_jobs(only: SyncJob, at: Time.current)

      assert parent.reload.syncing?
      retry_sync = parent.children.find_by!(syncable: @wallet)
      assert_equal 1, retry_sync.sync_stats.fetch("read_attempt")
      assert @wallet.reload.status_preview?
      assert_equal 20_000_000, @wallet.balance_sats
      assert_nil @wallet.last_error
      assert_enqueued_with(job: SyncJob, args: [ retry_sync ], at: 1.second.from_now)

      travel 1.second
      perform_enqueued_jobs(only: SyncJob, at: Time.current)
      assert retry_sync.reload.completed?
      assert parent.reload.completed?
      assert @wallet.reload.status_preview?
      assert_equal 30_000_000, @wallet.balance_sats
    end
  end

  test "an explorer rate limit is retried after a minute" do
    @provider.stubs(:get_address).raises(Provider::MempoolSpace::RateLimitError)
    SyncJob.expects(:set).with(wait: 1.minute).returns(stub(perform_later: true))
    parent = @wallet.syncs.create!
    parent.perform
    assert parent.reload.syncing?
    refute @wallet.reload.status_failed?
  end

  test "a transient error that outlasts its retries fails the wallet" do
    @provider.stubs(:tip_hash).returns(*%w[a b c d e f])
    sync = @wallet.syncs.create!
    sync.perform
    2.times do
      sync = sync.children.find_by!(syncable: @wallet)
      sync.perform
    end
    assert sync.reload.failed?
    assert @wallet.reload.status_failed?
    assert_equal "BitcoinWalletAccount::Snapshot::ChangedTip", @wallet.last_error
  end

  test "independent wallet parents cannot borrow each other's pending read" do
    first = @wallet.onchain_wallet_item.syncs.create!
    second = @wallet.onchain_wallet_item.syncs.create!
    one = @wallet.sync_later(parent_sync: first)
    two = @wallet.sync_later(parent_sync: second)
    refute_equal one.id, two.id
    assert_equal first.id, one.parent_id
    assert_equal second.id, two.parent_id
    assert_equal two.id, @wallet.sync_later(parent_sync: second).id
  end

  test "a request without a parent does not borrow a parent's pending read" do
    parent = @wallet.onchain_wallet_item.syncs.create!
    owned = @wallet.sync_later(parent_sync: parent)
    own = @wallet.sync_later
    refute_equal owned.id, own.id
    assert_nil own.parent_id
    assert_equal own.id, @wallet.sync_later.id
  end

  test "a parent does not adopt a pending read queued without one" do
    own = @wallet.sync_later
    parent = @wallet.onchain_wallet_item.syncs.create!
    owned = @wallet.sync_later(parent_sync: parent)
    refute_equal own.id, owned.id
    parent.request_cancel!
    assert owned.reload.stale?
    assert own.reload.pending?
  end

  test "source changes during a running wallet sync receive a follow-up read" do
    current = @wallet.syncs.create!(status: "syncing")
    @wallet.sources_changed!
    next_sync = @wallet.syncs.pending.first
    assert next_sync
    refute_equal current.id, next_sync.id
  end

  test "advisory lock contention defers completion until its read can run" do
    config = ActiveRecord::Base.connection_pool.db_config.configuration_hash
    key = Digest::SHA256.digest("bitcoin-wallet-sync:#{@wallet.id}").unpack1("q>")
    other = PG.connect(dbname: config[:database], host: config[:host], port: config[:port],
      user: config[:username] || config[:user], password: config[:password])
    other.exec("SELECT pg_advisory_lock(#{key})")
    parent = @wallet.syncs.create!
    parent.perform
    assert_empty @provider.reads
    assert parent.reload.syncing?
    continuation = parent.children.find_by!(syncable: @wallet)
    other.close
    other = nil

    continuation.perform
    assert continuation.reload.completed?
    assert parent.reload.completed?
    assert_equal 30_000_000, @wallet.reload.balance_sats
  ensure
    other&.close
  end

  test "a sync waiting on another read backs off and reuses its result" do
    config = ActiveRecord::Base.connection_pool.db_config.configuration_hash
    key = Digest::SHA256.digest("bitcoin-wallet-sync:#{@wallet.id}").unpack1("q>")
    other = PG.connect(dbname: config[:database], host: config[:host], port: config[:port],
      user: config[:username] || config[:user], password: config[:password])
    other.exec("SELECT pg_advisory_lock(#{key})")
    parent = @wallet.syncs.create!
    parent.perform
    waiting = parent.children.find_by!(syncable: @wallet)
    assert_equal 1, waiting.sync_stats.fetch("lock_waits")
    waiting.perform
    waiting = waiting.children.find_by!(syncable: @wallet)
    assert_equal 2, waiting.sync_stats.fetch("lock_waits")
    other.close
    other = nil

    @wallet.update!(last_synced_at: Time.current)
    waiting.perform
    assert_empty @provider.reads
    assert parent.reload.completed?
  ensure
    other&.close
  end

  test "cancellation stops a queued wallet read" do
    parent = @wallet.syncs.create!
    parent.request_cancel!
    @provider.expects(:get_address).never
    parent.perform
    assert parent.reload.stale?
    assert_equal 20_000_000, @wallet.reload.balance_sats
  end
end
