require "test_helper"

class CoinstatsItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @coinstats_item = CoinstatsItem.create!(
      family: @family,
      name: "Test CoinStats Connection",
      api_key: "test_api_key_123"
    )

    @mock_provider = mock("Provider::Coinstats")
    # Stub DeFi endpoint globally — individual tests override if needed
    @mock_provider.stubs(:get_wallet_defi).returns(success_response({ protocols: [] }))
    # Transaction syncs finish by the first check unless a test says otherwise
    @mock_provider.stubs(:sync_wallet_transactions).returns(success_response({ status: "syncing" }))
    @mock_provider.stubs(:get_wallet_sync_status).returns(success_response({ status: "synced" }))
    @mock_provider.stubs(:get_wallet_profit_loss).returns(success_response({ result: [] }))
    CoinstatsItem::Importer.any_instance.stubs(:sleep)
  end

  # Helper to wrap data in Provider::Response
  def success_response(data)
    Provider::Response.new(success?: true, data: data, error: nil)
  end

  def error_response(message)
    Provider::Response.new(success?: false, data: nil, error: Provider::Error.new(message))
  end

  def link_wallet(address, blockchain: "ethereum", coin: blockchain)
    account = @family.accounts.create!(accountable: Crypto.create!, name: address, balance: 0, currency: "USD")
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: address, currency: "USD", account_id: coin, wallet_address: address,
      raw_payload: { address: address, blockchain: blockchain }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)
    coinstats_account
  end

  def eth_transaction(hash, address: "0x123abc")
    { hash: { id: hash }, address: address, connectionId: "ethereum", type: "Received", date: "2026-12-01T10:00:00.000Z", transactions: [ { items: [ { coin: { id: "ethereum" } } ] } ] }
  end

  def stub_eth_wallet(amount: 1.5)
    balances = [ { coinId: "ethereum", name: "Ethereum", symbol: "ETH", amount: amount, price: 2000 } ]
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([ { address: "0x123abc", connectionId: "ethereum", balances: balances } ]))
    @mock_provider.stubs(:extract_wallet_balance).returns(balances)
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [] }))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])
  end

  # Bought at 1000 and 1500, with the 1000 ones sold since: what is left cost 1500.
  # 1.5 ETH held at a price of $2,000, of which `bought` were bought and the rest received.
  def eth_profit_loss(held_average: 1500, bought: 1.5)
    success_response({ result: [ {
      count: 1.5, coin: { identifier: "ethereum", symbol: "ETH" },
      averageBuy: { allTime: { USD: 1250, BTC: 0.02 }, unrealized: { USD: held_average, BTC: 0.03 } },
      profit: { unrealized: { USD: bought * (2000 - held_average) } },
      profitPercent: { unrealized: { USD: (2000 - held_average) * 100.0 / held_average } }
    } ] })
  end

  # Parse responses as the real client does, so tests cover what ends up on each account.
  def extract_transactions_from_result
    real = Provider::Coinstats.new("test_api_key")
    @mock_provider.define_singleton_method(:extract_wallet_transactions) { |*args| real.extract_wallet_transactions(*args) }
  end

  def transaction_hashes(coinstats_account)
    coinstats_account.reload.raw_transactions_payload.to_a.map { |tx| tx.dig("hash", "id") }
  end

  test "drops transactions stored for a wallet that belong to another one" do
    wallets = %w[0xaaa 0xbbb].map { |address| link_wallet(address) }
    unnamed = %w[own others edited matched receipt pledged].map { |hash| eth_transaction(hash).except(:address, :connectionId) }
    wallets.first.update!(raw_transactions_payload: [ *unnamed, eth_transaction("named", address: "0xbbb") ])
    entries = %w[own others edited matched receipt pledged named].index_with do |hash|
      wallets.first.account.entries.create!(
        entryable: Transaction.new, external_id: "coinstats_#{hash}", source: "coinstats", name: hash, amount: -1, currency: "USD", date: Date.current
      )
    end
    entries["edited"].mark_user_modified!
    entries["receipt"].transaction.attachments.attach(io: StringIO.new("receipt"), filename: "receipt.pdf", content_type: "application/pdf")
    entries["pledged"].transaction.update!(extra: { "goal" => { "pledge_id" => SecureRandom.uuid } })
    bank = @family.accounts.create!(accountable: Depository.new, name: "Bank", balance: 0, currency: "USD")
    withdrawal = bank.entries.create!(entryable: Transaction.new, name: "Withdrawal", amount: 1, currency: "USD", date: Date.current)
    Transfer.create!(inflow_transaction: entries["matched"].transaction, outflow_transaction: withdrawal.transaction, status: "confirmed")
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xaaa").returns(success_response({ result: [ eth_transaction("own", address: "0xaaa") ] }))
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xbbb").returns(success_response({ result: [ eth_transaction("others", address: "0xbbb") ] }))

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal [ %w[own], %w[others] ], wallets.map { |wallet| transaction_hashes(wallet) }
    assert_equal %w[edited matched own pledged receipt], wallets.first.account.entries.reload.map(&:name).sort
  end

  test "imports a wallet's transactions however CoinStats names the wallet" do
    wallet = link_wallet("0xaaa")
    wallet.update!(raw_payload: wallet.raw_payload.merge("blockchain" => "binacesmartchain"))
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).with("binacesmartchain:0xaaa")
      .returns(success_response({ result: [ eth_transaction("bnb").except(:address).merge(connectionId: "binancesmartchain") ] }))

    2.times { CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import }

    assert_equal %w[bnb], transaction_hashes(wallet)
  end

  test "keeps older stored transactions of a connection's only wallet" do
    wallet = link_wallet("0xaaa")
    wallet.update!(raw_transactions_payload: [ eth_transaction("older").except(:address, :connectionId) ])
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [ eth_transaction("new", address: "0xaaa") ] }))

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal %w[older new], transaction_hashes(wallet)

    # They were stored while the wallet was the only one, so they stay its own.
    link_wallet("0xbbb")
    CoinstatsItem::Importer.new(@coinstats_item.reload, coinstats_provider: @mock_provider).import

    assert_equal %w[older new], transaction_hashes(wallet)
  end

  test "older stored transactions of a connection's only wallet stay its own when none are read again" do
    [ success_response({ result: [] }), error_response("CoinStats is unavailable") ].each do |unread|
      @coinstats_item = CoinstatsItem.create!(family: @family, name: "Connection", api_key: "test_api_key_123")
      wallet = link_wallet("0xaaa")
      wallet.update!(raw_transactions_payload: [ eth_transaction("older").except(:address, :connectionId) ])
      extract_transactions_from_result
      @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
      @mock_provider.stubs(:extract_wallet_balance).returns([])
      @mock_provider.stubs(:get_wallet_transactions).returns(unread)

      CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

      link_wallet("0xbbb")
      @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [] }))
      CoinstatsItem::Importer.new(@coinstats_item.reload, coinstats_provider: @mock_provider).import

      assert_equal %w[older], transaction_hashes(wallet)
    end
  end

  test "an unfinished refresh doesn't tell which stored transactions are another wallet's" do
    wallets = %w[0xaaa 0xbbb].map { |address| link_wallet(address) }
    wallets.first.update!(raw_transactions_payload: [ eth_transaction("unlisted").except(:address, :connectionId) ])
    entry = wallets.first.account.entries.create!(
      entryable: Transaction.new, external_id: "coinstats_unlisted", source: "coinstats", name: "unlisted", amount: -1, currency: "USD", date: Date.current
    )
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [] }))
    @mock_provider.stubs(:get_wallet_sync_status).returns(success_response({ status: "syncing" }))

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal %w[unlisted], transaction_hashes(wallets.first)
    assert Entry.exists?(entry.id)

    @mock_provider.stubs(:get_wallet_sync_status).returns(success_response({ status: "synced" }))
    CoinstatsItem::Importer.new(@coinstats_item.reload, coinstats_provider: @mock_provider).import

    assert_empty transaction_hashes(wallets.first)
    assert_not Entry.exists?(entry.id)
  end

  test "a stored transaction is the wallet's when no other linked wallet has its address" do
    wallets = %w[0xaaa 0xbbb].map { |address| link_wallet(address) }
    stored = [
      eth_transaction("respelled", address: "0xAAA").merge(connectionId: "eth"),
      eth_transaction("chainless", address: "0xaaa").except(:connectionId),
      eth_transaction("unlinked", address: "0xccc")
    ]
    wallets.first.update!(raw_transactions_payload: stored)
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [] }))

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal %w[respelled chainless], transaction_hashes(wallets.first)
    assert_equal [ %w[0xaaa ethereum] ], wallets.first.raw_transactions_payload.map { |tx| tx.values_at("address", "connectionId") }.uniq

    # Linked on another blockchain too, the address no longer tells whose they are.
    link_wallet("0xaaa", blockchain: "base")
    wallets.first.update!(raw_transactions_payload: stored)
    CoinstatsItem::Importer.new(@coinstats_item.reload, coinstats_provider: @mock_provider).import

    assert_empty transaction_hashes(wallets.first)
  end

  test "stores no transactions for a wallet coin without a coin ID" do
    wallet = link_wallet("0xaaa")
    wallet.update_columns(account_id: nil)
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [ eth_transaction("any", address: "0xaaa") ] }))

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_empty transaction_hashes(wallet)
  end

  test "an account that can't be updated is reported without stopping the others" do
    failing, updated = %w[0xaaa 0xbbb].map { |address| link_wallet(address) }
    failing.update_columns(currency: "")
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xaaa").returns(success_response({ result: [ eth_transaction("own", address: "0xaaa") ] }))
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xbbb").returns(success_response({ result: [ eth_transaction("others", address: "0xbbb") ] }))

    result = nil
    message = "CoinStats account could not be updated"
    assert_difference -> { DebugLogEntry.where(message: message).count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    assert_not result[:success]
    assert_equal %w[others], transaction_hashes(updated)
    entry = DebugLogEntry.find_by!(message: message)
    assert_equal [ "error", failing.id, failing.account_provider.id ], [ entry.level, entry.metadata["coinstats_account_id"], entry.account_provider_id ]
  end

  test "reports why CoinStats could not sync a wallet's transactions" do
    link_wallet("0x123abc")
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_sync_status).returns(success_response({ status: "error", message: "Wallet is not supported" }))
    @mock_provider.expects(:get_wallet_transactions).never

    result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_not result[:success]
    entry = DebugLogEntry.find_by!(message: "CoinStats wallet transactions could not be refreshed")
    assert_equal 'CoinStats wallet sync status: "error". Wallet is not supported', entry.metadata["error_message"]
  end

  test "an empty answer still tells which stored transactions are another wallet's" do
    wallets = %w[0xaaa 0xbbb].map { |address| link_wallet(address) }
    wallets.first.update!(raw_transactions_payload: [ eth_transaction("own", address: "0xaaa"), eth_transaction("others", address: "0xbbb") ])
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [] }))

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal %w[own], transaction_hashes(wallets.first)
  end

  test "keeps a stored transaction that may be the wallet's and is older than the ones read for it" do
    wallets = %w[0xaaa 0xbbb].map { |address| link_wallet(address) }
    unnamed = ->(hash, date) { eth_transaction(hash).except(:address, :connectionId).merge(date: date) }
    stored = [
      unnamed.call("older", "2026-10-01T10:00:00.000Z"),
      unnamed.call("at_the_oldest", "2026-11-01T10:00:00.000Z"),
      unnamed.call("undated", nil),
      unnamed.call("newer", "2026-11-01T10:00:01.000Z"),
      eth_transaction("named", address: "0xbbb").merge(date: "2026-10-01T10:00:00.000Z")
    ]
    wallets.first.update!(raw_transactions_payload: stored)
    wallets.last.update!(raw_transactions_payload: stored.first(1))
    entry_for = ->(wallet, hash) do
      wallet.account.entries.create!(
        entryable: Transaction.new, external_id: "coinstats_#{hash}", source: "coinstats", name: hash, amount: -1, currency: "USD", date: Date.current
      )
    end
    entries = stored.to_h { |transaction| [ transaction.dig(:hash, :id), entry_for.call(wallets.first, transaction.dig(:hash, :id)) ] }
    others_entry = entry_for.call(wallets.last, "older")
    listed, others_listed = %w[0xaaa 0xbbb].map do |address|
      Array.new(Provider::Coinstats::WALLET_TRANSACTIONS_LIMIT) do |index|
        eth_transaction("#{address}_#{index}", address: address).merge(date: (Time.utc(2026, 11, 1, 10) + index.hours).iso8601(3))
      end
    end
    listed_hashes = listed.map { |transaction| transaction.dig(:hash, :id) }
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    # One short of the most a list holds, the other wallet's is its whole history.
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xbbb").returns(success_response({ result: others_listed.drop(1) }))
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xaaa").returns(success_response({ result: listed }))

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    kept = %w[older at_the_oldest undated]
    assert_equal kept, transaction_hashes(wallets.first) - listed_hashes
    assert_equal kept.sort, entries.select { |_hash, entry| Entry.exists?(entry.id) }.keys.sort
    assert_not_includes transaction_hashes(wallets.last), "older"
    assert_not Entry.exists?(others_entry.id)

    # A shorter list that lacks a transaction known to be the wallet's isn't all it has.
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xaaa").returns(success_response({ result: listed.drop(1) }))
    CoinstatsItem::Importer.new(@coinstats_item.reload, coinstats_provider: @mock_provider).import

    assert_equal kept, transaction_hashes(wallets.first) - listed_hashes
    assert_equal kept.sort, entries.select { |_hash, entry| Entry.exists?(entry.id) }.keys.sort
  end

  test "takes a list for all a wallet has only if it has the transactions known to be the wallet's" do
    wallets = %w[0xaaa 0xbbb].map { |address| link_wallet(address) }
    dollar = link_wallet("0xaaa", coin: "usd-coin")
    # Newer than what the list holds, and of no wallet the importer can tell.
    unnamed = ->(hash, coin) do
      eth_transaction(hash).except(:address, :connectionId).merge(date: "2026-12-05T10:00:00.000Z", transactions: [ { items: [ { coin: { id: coin } } ] } ])
    end
    wallets.first.update!(raw_transactions_payload: [ unnamed.call("unnamed", "ethereum"), eth_transaction("known", address: "0xaaa") ])
    dollar.update!(raw_transactions_payload: [ unnamed.call("unnamed_usdc", "usd-coin") ])
    entries = [ [ wallets.first, "unnamed" ], [ dollar, "unnamed_usdc" ] ].map do |coin, hash|
      coin.account.entries.create!(
        entryable: Transaction.new, external_id: "coinstats_#{hash}", source: "coinstats", name: hash, amount: -1, currency: "USD", date: Date.current
      )
    end
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xbbb").returns(success_response({ result: [] }))
    import_listed = ->(*hashes) do
      listed = hashes.map { |hash| eth_transaction(hash, address: "0xaaa") }
      @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xaaa").returns(success_response({ result: listed }))
      CoinstatsItem::Importer.new(@coinstats_item.reload, coinstats_provider: @mock_provider).import
    end

    # Known to the wallet's other coin, what the list leaves out tells for both.
    import_listed.call("latest")
    import_listed.call
    assert_equal %w[known latest unnamed], transaction_hashes(wallets.first).sort
    assert_equal %w[unnamed_usdc], transaction_hashes(dollar)
    assert entries.all? { |entry| Entry.exists?(entry.id) }

    import_listed.call("known", "latest")
    assert_equal %w[known latest], transaction_hashes(wallets.first).sort
    assert_empty transaction_hashes(dollar)
    assert entries.none? { |entry| Entry.exists?(entry.id) }
  end

  test "drops a stored transaction CoinStats corrected to no longer involve the coin" do
    wallet = link_wallet("0xaaa")
    wallet.update!(raw_transactions_payload: [ eth_transaction("kept", address: "0xaaa"), eth_transaction("corrected", address: "0xaaa") ])
    entries = %w[kept corrected].map do |hash|
      wallet.account.entries.create!(
        entryable: Transaction.new, external_id: "coinstats_#{hash}", source: "coinstats", name: hash, amount: -1, currency: "USD", date: Date.current
      )
    end
    corrected = eth_transaction("corrected", address: "0xaaa").merge(transactions: [ { items: [ { coin: { id: "usd-coin" } } ] } ])
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [ corrected ] }))

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal %w[kept], transaction_hashes(wallet)
    assert_equal [ true, false ], entries.map { |entry| Entry.exists?(entry.id) }
  end

  test "keeps a stored transaction listed until its entry is removed" do
    wallets = %w[0xaaa 0xbbb].map { |address| link_wallet(address) }
    wallets.first.update!(raw_transactions_payload: [ eth_transaction("others", address: "0xbbb") ])
    wallets.first.account.entries.create!(
      entryable: Transaction.new, external_id: "coinstats_others", source: "coinstats", name: "others", amount: -1, currency: "USD", date: Date.current
    )
    extract_transactions_from_result
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: [ eth_transaction("own", address: "0xaaa") ] }))
    Entry.any_instance.stubs(:destroy!).raises(ActiveRecord::RecordNotDestroyed)

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal %w[others], transaction_hashes(wallets.first)
  end

  test "returns early when no linked accounts" do
    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)

    result = importer.import

    assert result[:success]
    assert_equal 0, result[:accounts_updated]
    assert_equal 0, result[:transactions_imported]
  end

  test "updates linked accounts with balance data" do
    # Create a linked coinstats account
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Test Ethereum",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum Wallet",
      currency: "USD",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    # Mock balance response
    balance_data = [
      { coinId: "ethereum", name: "Ethereum", symbol: "ETH", amount: 1.5, price: 2000, imgUrl: "https://example.com/eth.png" }
    ]

    bulk_response = [
      { blockchain: "ethereum", address: "0x123abc", connectionId: "ethereum", balances: balance_data }
    ]

    @mock_provider.expects(:get_wallet_balances)
      .with("ethereum:0x123abc")
      .returns(success_response(bulk_response))

    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "0x123abc", "ethereum")
      .returns(balance_data)

    bulk_transactions_response = [
      { blockchain: "ethereum", address: "0x123abc", connectionId: "ethereum", transactions: [] }
    ]

    @mock_provider.expects(:get_wallet_transactions)
      .with("ethereum:0x123abc")
      .returns(success_response(bulk_transactions_response))

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "0x123abc", "ethereum")
      .returns([])

    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)
    result = importer.import

    assert result[:success]
    assert_equal 1, result[:accounts_updated]
    assert_equal 0, result[:accounts_failed]
  end

  test "skips account when missing address or blockchain" do
    # Create a linked account with missing wallet info
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Test Crypto",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Missing Info Wallet",
      currency: "USD",
      raw_payload: {} # Missing address and blockchain
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)
    result = importer.import

    # The import succeeds but no accounts are updated (missing info returns success: false)
    assert result[:success] # No exceptions = success
    assert_equal 0, result[:accounts_updated]
    assert_equal 0, result[:accounts_failed] # Doesn't count as "failed" - only exceptions do
  end

  test "imports transactions and merges with existing" do
    # Create a linked coinstats account with existing transactions
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Test Ethereum",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum Wallet",
      currency: "USD",
      account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" },
      raw_transactions_payload: [
        { hash: { id: "0xexisting1" }, type: "Received", date: "2025-01-01T10:00:00.000Z", transactions: [ { items: [ { coin: { id: "ethereum" } } ] } ] }
      ]
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    balance_data = [
      { coinId: "ethereum", name: "Ethereum", symbol: "ETH", amount: 2.0, price: 2500 }
    ]

    bulk_response = [
      { blockchain: "ethereum", address: "0x123abc", connectionId: "ethereum", balances: balance_data }
    ]

    @mock_provider.expects(:get_wallet_balances)
      .with("ethereum:0x123abc")
      .returns(success_response(bulk_response))

    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "0x123abc", "ethereum")
      .returns(balance_data)

    new_transactions = [
      { hash: { id: "0xexisting1" }, type: "Received", date: "2025-01-01T10:00:00.000Z", transactions: [ { items: [ { coin: { id: "ethereum" } } ] } ] }, # duplicate
      { hash: { id: "0xnew1" }, type: "Sent", date: "2025-01-02T11:00:00.000Z", transactions: [ { items: [ { coin: { id: "ethereum" } } ] } ] } # new
    ]

    bulk_transactions_response = [
      { blockchain: "ethereum", address: "0x123abc", connectionId: "ethereum", transactions: new_transactions }
    ]

    @mock_provider.expects(:get_wallet_transactions)
      .with("ethereum:0x123abc")
      .returns(success_response(bulk_transactions_response))

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "0x123abc", "ethereum")
      .returns(new_transactions)

    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)
    result = importer.import

    assert result[:success]
    assert_equal 1, result[:accounts_updated]

    # Should have 2 transactions (1 existing + 1 new, no duplicate)
    coinstats_account.reload
    assert_equal 2, coinstats_account.raw_transactions_payload.count
  end

  test "a transaction CoinStats corrected replaces the stored one" do
    account = @family.accounts.create!(accountable: Crypto.create!, name: "Ethereum", balance: 1000, currency: "USD")
    transaction = ->(count) { { "hash" => { "id" => "0x1" }, "type" => "Received", "date" => "2025-01-01T10:00:00.000Z", "transactions" => [ { "items" => [ { "count" => count, "coin" => { "id" => "ethereum" } } ] } ] } }
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum", currency: "USD", account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" },
      raw_transactions_payload: [ transaction.call(25) ]
    )
    AccountProvider.create!(account: account, provider: coinstats_account)
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([ { address: "0x123abc" } ]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([ transaction.call(2) ])

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal [ transaction.call(2).merge("address" => "0x123abc", "connectionId" => "ethereum") ], coinstats_account.reload.raw_transactions_payload
  end

  test "still updates the balance when the transactions fetch is rate limited" do
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Test Ethereum",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum Wallet",
      currency: "USD",
      current_balance: 1000,
      raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    balance_data = [
      { coinId: "ethereum", name: "Ethereum", symbol: "ETH", amount: 1.0, price: 2000 }
    ]

    bulk_response = [
      { blockchain: "ethereum", address: "0x123abc", connectionId: "ethereum", balances: balance_data }
    ]

    @mock_provider.expects(:get_wallet_balances)
      .with("ethereum:0x123abc")
      .returns(success_response(bulk_response))

    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "0x123abc", "ethereum")
      .returns(balance_data)

    @mock_provider.expects(:get_wallet_transactions)
      .with("ethereum:0x123abc")
      .raises(Provider::Coinstats::RateLimitError.new("Rate limited"))

    @mock_provider.expects(:extract_wallet_transactions).never

    result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    refute result[:success]
    assert_equal 1, result[:accounts_updated]
    assert_equal 0, result[:accounts_failed]
    assert_equal 0, result[:transactions_imported]
    assert_equal [ "ethereum:0x123abc" ], result[:transactions_failed_wallets]
    assert_equal 2000.0, coinstats_account.reload.current_balance.to_f
  end

  test "preserves exchange portfolio snapshot when portfolio coin fetch is missing" do
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Bitvavo",
      balance: 250,
      cash_balance: 10,
      currency: "EUR"
    )

    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Bitvavo",
      currency: "EUR",
      account_id: "exchange_portfolio:portfolio_123",
      wallet_address: "portfolio_123",
      current_balance: 250,
      raw_payload: {
        source: "exchange",
        portfolio_account: true,
        portfolio_id: "portfolio_123",
        connection_id: "bitvavo",
        exchange_name: "Bitvavo",
        coins: [
          {
            coin: { identifier: "bitcoin", symbol: "BTC", name: "Bitcoin" },
            count: "0.003",
            price: { EUR: "80000" }
          },
          {
            coin: { identifier: "FiatCoin:eur", symbol: "EUR", name: "Euro", isFiat: true },
            count: "10",
            price: { EUR: "1" }
          }
        ]
      },
      raw_transactions_payload: []
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    @mock_provider.expects(:sync_exchange).with(portfolio_id: "portfolio_123").returns(success_response({}))
    @mock_provider.expects(:list_exchange_transactions)
      .with(portfolio_id: "portfolio_123", currency: "USD", from: nil)
      .returns([])
    @mock_provider.expects(:list_portfolio_coins)
      .with(portfolio_id: "portfolio_123")
      .returns(nil)

    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)

    assert_no_changes -> { coinstats_account.reload.current_balance.to_f } do
      result = importer.import
      assert result[:success]
      assert_equal 1, result[:accounts_updated]
      assert_equal 0, result[:transactions_imported]
    end

    reloaded = coinstats_account.reload
    assert_equal "portfolio_123", reloaded.raw_payload["portfolio_id"]
    assert_equal 2, reloaded.raw_payload["coins"].size
    assert_equal 250.0, reloaded.current_balance.to_f
  end

  test "writes an empty exchange portfolio snapshot when CoinStats returns an empty portfolio" do
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Bitvavo",
      balance: 250,
      cash_balance: 10,
      currency: "EUR"
    )

    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Bitvavo",
      currency: "EUR",
      account_id: "exchange_portfolio:portfolio_123",
      wallet_address: "portfolio_123",
      current_balance: 250,
      raw_payload: {
        source: "exchange",
        portfolio_account: true,
        portfolio_id: "portfolio_123",
        connection_id: "bitvavo",
        exchange_name: "Bitvavo",
        coins: [
          {
            coin: { identifier: "bitcoin", symbol: "BTC", name: "Bitcoin" },
            count: "0.003",
            price: { EUR: "80000" }
          }
        ]
      },
      raw_transactions_payload: []
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    @mock_provider.expects(:sync_exchange).with(portfolio_id: "portfolio_123").returns(success_response({}))
    @mock_provider.expects(:list_exchange_transactions)
      .with(portfolio_id: "portfolio_123", currency: "USD", from: nil)
      .returns([])
    @mock_provider.expects(:list_portfolio_coins)
      .with(portfolio_id: "portfolio_123")
      .returns([])

    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)
    result = importer.import

    assert result[:success]
    assert_equal 1, result[:accounts_updated]

    reloaded = coinstats_account.reload
    assert_equal 0.0, reloaded.current_balance.to_f
    assert_equal [], reloaded.raw_payload["coins"]
  end

  test "calculates balance from matching token only, not all tokens" do
    # Create two accounts for different tokens in the same wallet
    crypto1 = Crypto.create!
    account1 = @family.accounts.create!(
      accountable: crypto1,
      name: "Ethereum (0xmu...ulti)",
      balance: 0,
      currency: "USD"
    )
    coinstats_account1 = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum (0xmu...ulti)",
      currency: "USD",
      account_id: "ethereum",
      raw_payload: { address: "0xmulti", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account1, provider: coinstats_account1)

    crypto2 = Crypto.create!
    account2 = @family.accounts.create!(
      accountable: crypto2,
      name: "Dai Stablecoin (0xmu...ulti)",
      balance: 0,
      currency: "USD"
    )
    coinstats_account2 = @coinstats_item.coinstats_accounts.create!(
      name: "Dai Stablecoin (0xmu...ulti)",
      currency: "USD",
      account_id: "dai",
      raw_payload: { address: "0xmulti", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account2, provider: coinstats_account2)

    # Multiple tokens with different values
    balance_data = [
      { coinId: "ethereum", name: "Ethereum", symbol: "ETH", amount: 2.0, price: 2000 }, # $4000
      { coinId: "dai", name: "Dai Stablecoin", symbol: "DAI", amount: 1000, price: 1 }   # $1000
    ]

    # Both accounts share the same wallet address/blockchain, so only one unique wallet
    bulk_response = [
      { blockchain: "ethereum", address: "0xmulti", connectionId: "ethereum", balances: balance_data }
    ]

    @mock_provider.expects(:get_wallet_balances)
      .with("ethereum:0xmulti")
      .returns(success_response(bulk_response))

    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "0xmulti", "ethereum")
      .returns(balance_data)
      .twice

    bulk_transactions_response = [
      { blockchain: "ethereum", address: "0xmulti", connectionId: "ethereum", transactions: [] }
    ]

    @mock_provider.expects(:get_wallet_transactions)
      .with("ethereum:0xmulti")
      .returns(success_response(bulk_transactions_response))

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "0xmulti", "ethereum")
      .returns([])
      .twice

    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)
    importer.import

    coinstats_account1.reload
    coinstats_account2.reload

    # Each account should have only its matching token's balance, not the total
    # ETH: 2.0 * 2000 = $4000
    assert_equal 4000.0, coinstats_account1.current_balance.to_f
    # DAI: 1000 * 1 = $1000
    assert_equal 1000.0, coinstats_account2.current_balance.to_f
  end

  test "handles api errors for individual accounts without failing entire import" do
    crypto1 = Crypto.create!
    account1 = @family.accounts.create!(
      accountable: crypto1,
      name: "Working Wallet",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account1 = @coinstats_item.coinstats_accounts.create!(
      name: "Working Wallet",
      currency: "USD",
      raw_payload: { address: "0xworking", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account1, provider: coinstats_account1)

    crypto2 = Crypto.create!
    account2 = @family.accounts.create!(
      accountable: crypto2,
      name: "Failing Wallet",
      balance: 500,
      currency: "USD"
    )
    coinstats_account2 = @coinstats_item.coinstats_accounts.create!(
      name: "Failing Wallet",
      currency: "USD",
      raw_payload: { address: "0xfailing", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account2, provider: coinstats_account2)

    # With multiple wallets, bulk endpoint is used
    # Bulk response includes only the working wallet's data
    bulk_response = [
      {
        blockchain: "ethereum",
        address: "0xworking",
        connectionId: "ethereum",
        balances: [ { coinId: "ethereum", name: "Ethereum", amount: 1.0, price: 2000 } ]
      }
      # 0xfailing not included - simulates partial failure or missing data
    ]

    @mock_provider.expects(:get_wallet_balances)
      .with("ethereum:0xfailing,ethereum:0xworking")
      .returns(success_response(bulk_response))

    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "0xworking", "ethereum")
      .returns([ { coinId: "ethereum", name: "Ethereum", amount: 1.0, price: 2000 } ])

    bulk_transactions_response = [
      {
        blockchain: "ethereum",
        address: "0xworking",
        connectionId: "ethereum",
        transactions: []
      }
    ]

    @mock_provider.expects(:get_wallet_transactions)
      .with("ethereum:0xworking")
      .returns(success_response(bulk_transactions_response))
    @mock_provider.expects(:get_wallet_transactions)
      .with("ethereum:0xfailing")
      .returns(success_response(bulk_transactions_response))

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "0xworking", "ethereum")
      .returns([])

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "0xfailing", "ethereum")
      .returns([])

    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)
    result = importer.import

    assert result[:success] # Both accounts updated (one with empty balance)
    assert_equal 2, result[:accounts_updated]
    assert_equal 0, result[:accounts_failed]
  end

  test "multi-wallet import preserves an existing wallet when bulk response omits it" do
    crypto1 = Crypto.create!
    account1 = @family.accounts.create!(
      accountable: crypto1,
      name: "Working Wallet",
      balance: 2000,
      currency: "USD"
    )
    coinstats_account1 = @coinstats_item.coinstats_accounts.create!(
      name: "Working Wallet",
      currency: "USD",
      current_balance: 2000,
      account_id: "ethereum",
      raw_payload: {
        address: "0xworking",
        blockchain: "ethereum",
        coinId: "ethereum",
        amount: 1.0,
        price: 2000,
        balance: 2000
      }
    )
    AccountProvider.create!(account: account1, provider: coinstats_account1)

    crypto2 = Crypto.create!
    account2 = @family.accounts.create!(
      accountable: crypto2,
      name: "DOGE Wallet",
      balance: 100,
      currency: "USD"
    )
    coinstats_account2 = @coinstats_item.coinstats_accounts.create!(
      name: "DOGE Wallet",
      currency: "USD",
      current_balance: 100,
      account_id: "dogecoin",
      raw_payload: {
        address: "Ddoge123",
        blockchain: "dogecoin",
        coinId: "dogecoin",
        amount: 1000,
        price: 0.1,
        balance: 100
      }
    )
    AccountProvider.create!(account: account2, provider: coinstats_account2)

    bulk_response = [
      {
        blockchain: "dogecoin",
        address: "Ddoge123",
        connectionId: "dogecoin",
        balances: [ { coinId: "dogecoin", name: "Dogecoin", amount: 1000, price: 0.1 } ]
      }
    ]

    @mock_provider.expects(:get_wallet_balances)
      .with("dogecoin:Ddoge123,ethereum:0xworking")
      .returns(success_response(bulk_response))

    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "Ddoge123", "dogecoin")
      .returns([ { coinId: "dogecoin", name: "Dogecoin", amount: 1000, price: 0.1 } ])

    bulk_transactions_response = [
      {
        blockchain: "dogecoin",
        address: "Ddoge123",
        connectionId: "dogecoin",
        transactions: []
      }
    ]

    @mock_provider.expects(:get_wallet_transactions)
      .with("ethereum:0xworking")
      .returns(success_response(bulk_transactions_response))
    @mock_provider.expects(:get_wallet_transactions)
      .with("dogecoin:Ddoge123")
      .returns(success_response(bulk_transactions_response))

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "0xworking", "ethereum")
      .returns([])

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "Ddoge123", "dogecoin")
      .returns([])

    assert_difference "DebugLogEntry.count", 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

      assert result[:success]
    end

    coinstats_account1.reload
    coinstats_account2.reload

    assert_equal 2000.0, coinstats_account1.current_balance.to_f, "missing wallet data should not zero an existing wallet"
    assert_equal 100.0, coinstats_account2.current_balance.to_f

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "provider_sync_error", entry.category
    assert_equal "warn", entry.level
    assert_equal "CoinStats wallet balance sync preserved existing snapshot because wallet was missing from bulk response", entry.message
    assert_equal "coinstats", entry.provider_key
    assert_equal @family.id, entry.family_id
    assert_equal coinstats_account1.account_provider.id, entry.account_provider_id
    assert_equal "wallet_missing_from_bulk_response", entry.metadata["reason"]
    assert_equal "0xworking", entry.metadata["wallet_address"]
  end

  test "bulk balance fetch failure preserves all existing wallet balances during import" do
    crypto1 = Crypto.create!
    account1 = @family.accounts.create!(
      accountable: crypto1,
      name: "Ethereum Wallet",
      balance: 2000,
      currency: "USD"
    )
    coinstats_account1 = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum Wallet",
      currency: "USD",
      current_balance: 2000,
      account_id: "ethereum",
      raw_payload: {
        address: "0xeth123",
        blockchain: "ethereum",
        coinId: "ethereum",
        amount: 1.0,
        price: 2000,
        balance: 2000
      }
    )
    AccountProvider.create!(account: account1, provider: coinstats_account1)

    crypto2 = Crypto.create!
    account2 = @family.accounts.create!(
      accountable: crypto2,
      name: "DOGE Wallet",
      balance: 100,
      currency: "USD"
    )
    coinstats_account2 = @coinstats_item.coinstats_accounts.create!(
      name: "DOGE Wallet",
      currency: "USD",
      current_balance: 100,
      account_id: "dogecoin",
      raw_payload: {
        address: "Ddoge456",
        blockchain: "dogecoin",
        coinId: "dogecoin",
        amount: 1000,
        price: 0.1,
        balance: 100
      }
    )
    AccountProvider.create!(account: account2, provider: coinstats_account2)

    @mock_provider.expects(:get_wallet_balances)
      .with("dogecoin:Ddoge456,ethereum:0xeth123")
      .raises(Provider::Coinstats::Error.new("CoinStats timeout"))

    @mock_provider.expects(:get_wallet_transactions).with("ethereum:0xeth123").returns(success_response([]))
    @mock_provider.expects(:get_wallet_transactions).with("dogecoin:Ddoge456").returns(success_response([]))

    assert_difference "DebugLogEntry.count", 3 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

      assert result[:success]
    end

    coinstats_account1.reload
    coinstats_account2.reload

    assert_equal 2000.0, coinstats_account1.current_balance.to_f
    assert_equal 100.0, coinstats_account2.current_balance.to_f

    entries = DebugLogEntry.order(:created_at).last(3)
    fetch_failure_entry = entries.find { |entry| entry.message == "CoinStats bulk balance fetch failed" }
    assert_not_nil fetch_failure_entry
    assert_equal "provider_sync_error", fetch_failure_entry.category
    assert_equal "coinstats", fetch_failure_entry.provider_key
    assert_equal "CoinStats timeout", fetch_failure_entry.metadata["error_message"]

    preserved_entries = entries.select { |entry| entry.message == "CoinStats wallet balance sync preserved existing snapshot after bulk fetch failure" }
    assert_equal 2, preserved_entries.size
    assert_equal [ "0xeth123", "Ddoge456" ], preserved_entries.map { |entry| entry.metadata["wallet_address"] }.sort
  end

  test "failed bulk balance response is captured in the debug log and preserves wallet balances" do
    full_address = "0x1234567890abcdef1234567890abcdef12345678"
    account = @family.accounts.create!(accountable: Crypto.create!, name: "Ethereum Wallet", balance: 2000, currency: "USD")
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum Wallet", currency: "USD", current_balance: 2000, account_id: "ethereum",
      raw_payload: { address: full_address, blockchain: "ethereum", coinId: "ethereum", amount: 1.0, price: 2000, balance: 2000 }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    CoinstatsItem::DefiAccountManager.any_instance.stubs(:sync_wallet!).returns(true)
    @mock_provider.expects(:get_wallet_balances)
      .with("ethereum:#{full_address}")
      .returns(error_response("406 Not Acceptable"))
    @mock_provider.expects(:sync_wallet_transactions).never
    @mock_provider.expects(:get_wallet_transactions).never
    @mock_provider.expects(:extract_wallet_balance).never

    result = nil
    message = "CoinStats bulk balance fetch failed; existing wallet snapshots preserved"
    assert_difference -> { DebugLogEntry.where(message: message).count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    refute result[:success]
    assert result[:wallet_fetch_failed]
    assert_equal 2000.0, coinstats_account.reload.current_balance.to_f

    entry = DebugLogEntry.find_by!(message: message)
    assert_equal "provider_sync_error", entry.category
    assert_equal "warn", entry.level
    assert_equal "coinstats", entry.provider_key
    assert_equal @family.id, entry.family_id
    assert_equal [ "ethereum:0x1234...5678" ], entry.metadata["wallets"]
    assert_equal "Provider::Error", entry.metadata["error_class"]
    assert_equal "406 Not Acceptable", entry.metadata["error_message"]
    assert_not_includes entry.metadata.to_json, full_address
  end

  test "a failed transaction fetch is captured in the debug log" do
    account = @family.accounts.create!(accountable: Crypto.create!, name: "Ethereum Wallet", balance: 0, currency: "USD")
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum Wallet", currency: "USD", account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    CoinstatsItem::DefiAccountManager.any_instance.stubs(:sync_wallet!).returns(true)
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.expects(:get_wallet_transactions).raises(Provider::Coinstats::Error.new("CoinStats timeout"))

    result = nil
    message = "CoinStats wallet transactions could not be refreshed"
    assert_difference -> { DebugLogEntry.where(message: message).count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    refute result[:wallet_fetch_failed]
    assert_equal [ "ethereum:0x123abc" ], result[:transactions_failed_wallets]
    entry = DebugLogEntry.find_by!(message: message)
    assert_equal "Provider::Coinstats::Error", entry.metadata["error_class"]
    assert_equal "CoinStats timeout", entry.metadata["error_message"]
  end

  test "reads a wallet's transactions once the sync it requested has finished" do
    coinstats_account = link_wallet("0x123abc")
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])

    steps = sequence("transaction sync")
    @mock_provider.expects(:sync_wallet_transactions).with(address: "0x123abc", connection_id: "ethereum")
      .returns(success_response({ status: "syncing" })).in_sequence(steps)
    @mock_provider.expects(:get_wallet_sync_status).with(address: "0x123abc", connection_id: "ethereum").twice
      .returns(success_response({ status: "syncing" }), success_response({ status: "synced" })).in_sequence(steps)
    @mock_provider.expects(:get_wallet_transactions).with("ethereum:0x123abc").once
      .returns(success_response({ result: [ eth_transaction("0xnew") ] })).in_sequence(steps)
    extract_transactions_from_result

    result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert result[:success]
    assert_equal 1, result[:transactions_imported]
    assert_equal [ "0xnew" ], transaction_hashes(coinstats_account)
  end

  test "keeps each wallet's transactions on its own account" do
    first = link_wallet("0xfirst")
    second = link_wallet("0xsecond")
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xfirst").returns(success_response({ result: [ eth_transaction("0xa", address: "0xfirst") ] }))
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xsecond").returns(success_response({ result: [ eth_transaction("0xb", address: "0xsecond") ] }))
    extract_transactions_from_result

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_equal [ "0xa" ], transaction_hashes(first)
    assert_equal [ "0xb" ], transaction_hashes(second)
  end

  test "a wallet whose transaction sync fails does not stop the others" do
    failing = link_wallet("0xfailing")
    working = link_wallet("0xworking")
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:sync_wallet_transactions).with(address: "0xfailing", connection_id: "ethereum").returns(error_response("Credits limit reached"))
    @mock_provider.expects(:get_wallet_transactions).with("ethereum:0xfailing").never
    @mock_provider.stubs(:get_wallet_transactions).with("ethereum:0xworking").returns(success_response({ result: [ eth_transaction("0xa", address: "0xworking") ] }))
    extract_transactions_from_result

    result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    refute result[:success]
    assert_equal 2, result[:accounts_updated]
    assert_equal [ "ethereum:0xfailing" ], result[:transactions_failed_wallets]
    assert_equal [], transaction_hashes(failing)
    assert_equal [ "0xa" ], transaction_hashes(working)
  end

  test "reads what is there when a transaction sync outlasts the wait" do
    coinstats_account = link_wallet("0x123abc")
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.expects(:get_wallet_sync_status).times(CoinstatsItem::Importer::TRANSACTION_SYNC_POLL_DELAYS.size)
      .returns(success_response({ status: "syncing" }))
    @mock_provider.expects(:get_wallet_transactions).with("ethereum:0x123abc").once
      .returns(success_response({ result: [ eth_transaction("0xold") ] }))
    extract_transactions_from_result

    result = nil
    message = "CoinStats wallet transactions read before their refresh finished"
    assert_difference -> { DebugLogEntry.where(message: message).count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    assert result[:success]
    assert_equal [ "0xold" ], transaction_hashes(coinstats_account)
    entry = DebugLogEntry.find_by!(message: message)
    assert_equal [ "provider_sync_error", "warn", "coinstats", @family.id ], [ entry.category, entry.level, entry.provider_key, entry.family_id ]
    assert_equal @coinstats_item.id, entry.metadata["coinstats_item_id"]
    assert_equal "ethereum:0x123abc", entry.metadata["wallet"]
  end

  test "a wallet coin's holding shows the gain on what the coins still held cost" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet
    @mock_provider.expects(:get_wallet_profit_loss).with(address: "0x123abc", connection_id: "ethereum").once.returns(eth_profit_loss)

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process

    holding = coinstats_account.current_account.holdings.sole
    assert_equal Money.new(1500, "USD"), holding.avg_cost
    assert_equal Money.new(750, "USD"), holding.trend.value
  end

  test "a wallet coin's holding shows no gain once it includes coins that were not bought" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet
    @mock_provider.stubs(:get_wallet_profit_loss).returns(eth_profit_loss(bought: 1.49), eth_profit_loss(bought: 1))
    sync = -> do
      CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
      CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process
      coinstats_account.current_account.holdings.order(:date).last
    end

    # Interest adds coins that were never bought. That little does not hide the gain.
    assert_equal Money.new(1500, "USD"), sync.call.avg_cost

    travel 1.day do
      assert_nil sync.call.avg_cost
    end
  end

  test "reads average buy prices once a day and keeps them in between" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet
    @mock_provider.expects(:get_wallet_profit_loss).twice.returns(eth_profit_loss, eth_profit_loss(held_average: 1600))
    import = -> { CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import }

    travel_to Time.zone.local(2026, 12, 1, 6) do
      import.call
      assert_equal 1500, coinstats_account.reload.average_buy_price
    end

    travel_to Time.zone.local(2026, 12, 1, 18) do
      stub_eth_wallet(amount: 2)
      import.call
      import.call
      assert_equal 4000, coinstats_account.reload.current_balance
      assert_equal 1500, coinstats_account.average_buy_price
    end

    travel_to Time.zone.local(2026, 12, 2, 6) do
      import.call
      assert_equal 1600, coinstats_account.reload.average_buy_price
    end
  end

  test "a coin too cheap for its cost to be stored accurately has no cost basis" do
    { 0.00016 => nil, 0.0002 => 0.0002, 0.01234 => 0.0123 }.each do |average, stored|
      coinstats_account = link_wallet("0xpaid#{average}")
      coinstats_account.update!(raw_payload: coinstats_account.raw_payload.merge(
        symbol: "ETH", amount: 1.5, price: 1, averageBuy: { USD: average }
      ))

      CoinstatsAccount::HoldingsProcessor.new(coinstats_account).process

      cost_basis = coinstats_account.current_account.holdings.sole.reload.cost_basis
      stored ? assert_equal(stored.to_d, cost_basis) : assert_nil(cost_basis)
    end
  end

  test "drops an average buy price CoinStats no longer reports" do
    coinstats_account = link_wallet("0x123abc")
    coinstats_account.update!(raw_payload: coinstats_account.raw_payload.merge("averageBuy" => { "USD" => 1500 }, "average_buy_read_at" => "2026-11-30T12:00:00.000Z"))
    stub_eth_wallet

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert_nil coinstats_account.reload.average_buy_price
  end

  # The price is read once a day, of the coins bought by then: 1.49 of the 1.5 held here.
  test "a wallet coin's holding shows no gain once coins arrive that its average buy price is not of" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet
    @mock_provider.expects(:get_wallet_profit_loss).once.returns(eth_profit_loss(bought: 1.49))
    sync = -> do
      CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
      CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process
      coinstats_account.current_account.holdings.sole
    end

    assert_equal Money.new(1500, "USD"), sync.call.avg_cost

    stub_eth_wallet(amount: 1.51)
    assert_nil sync.call.avg_cost

    stub_eth_wallet(amount: 1.2)
    assert_equal Money.new(1500, "USD"), sync.call.avg_cost
  end

  test "a wallet coin's holding shows no gain once coins arrive that replace sold ones" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet
    @mock_provider.expects(:get_wallet_profit_loss).once.returns(eth_profit_loss)
    sync = -> do
      CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
      CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process
      coinstats_account.current_account.holdings.sole
    end

    assert_equal Money.new(1500, "USD"), sync.call.avg_cost

    stub_eth_wallet(amount: 0.75)
    assert_equal Money.new(1500, "USD"), sync.call.avg_cost

    stub_eth_wallet
    assert_nil sync.call.avg_cost
  end

  test "a wallet coin's average buy price read after a sale isn't kept for coins that arrive later" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet(amount: 0.75)
    @mock_provider.expects(:get_wallet_profit_loss).once.returns(eth_profit_loss)
    sync = -> do
      CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
      CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process
      coinstats_account.current_account.holdings.sole
    end

    assert_equal Money.new(1500, "USD"), sync.call.avg_cost

    stub_eth_wallet
    assert_nil sync.call.avg_cost
  end

  test "a wallet coin's holding shows no gain once coins arrive where as many had left" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet
    moved = ->(hash, type, count, at) do
      eth_transaction(hash).merge(type: type, date: at.iso8601(3), transactions: [ { items: [ { coin: { id: "ethereum" }, count: count } ] } ])
    end
    list = ->(transactions) do
      @mock_provider.stubs(:get_wallet_transactions).returns(success_response({ result: transactions }))
      @mock_provider.stubs(:extract_wallet_transactions).returns(transactions)
    end
    # Reading the average takes a while, and coins that arrive meanwhile may not be in it.
    travel_to Time.zone.local(2026, 12, 1, 12)
    started = Time.current
    @mock_provider.expects(:get_wallet_profit_loss).once.with { travel_to(started + 10.minutes) || true }.returns(eth_profit_loss)
    sync = -> do
      CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
      CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process
      coinstats_account.current_account.holdings.sole
    end

    # What arrived before the import that read the average is part of what it was read for.
    earlier = moved.call("earlier", "Received", 1.5, started - 1.hour)
    list.call([ earlier ])
    assert_equal Money.new(1500, "USD"), sync.call.avg_cost

    # The balance is the same again by the next sync.
    list.call([ moved.call("in", "Received", 1.2, started + 5.minutes), moved.call("out", "Sent", -1.2, started + 4.minutes), earlier ])
    assert_nil sync.call.avg_cost
  end

  test "leaves the cost the user gave a wallet coin when CoinStats reports none" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet
    @mock_provider.stubs(:get_wallet_profit_loss).returns(eth_profit_loss(bought: 1))
    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process
    holding = coinstats_account.current_account.holdings.sole
    holding.set_manual_cost_basis!(1800)

    CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process

    assert_equal [ 1800, "manual", true ], holding.reload.values_at(:cost_basis, :cost_basis_source, :cost_basis_locked)
  end

  test "drops an average buy price CoinStats stops reporting later the same day" do
    coinstats_account = link_wallet("0x123abc")
    coinstats_account.update!(raw_payload: coinstats_account.raw_payload.merge("averageBuy" => { "USD" => 1500 }, "average_buy_read_at" => "2026-11-30T12:00:00.000Z"))
    stub_eth_wallet
    @mock_provider.stubs(:get_wallet_profit_loss).returns(error_response("Credits limit reached"), eth_profit_loss(bought: 1))
    sync = -> do
      CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
      CoinstatsAccount::HoldingsProcessor.new(coinstats_account.reload).process
      coinstats_account.current_account.holdings.sole
    end

    assert_equal Money.new(1500, "USD"), sync.call.avg_cost
    assert_nil sync.call.avg_cost
  end

  test "does not read average buy prices from an unfinished transaction sync" do
    coinstats_account = link_wallet("0x123abc")
    stub_eth_wallet
    @mock_provider.stubs(:get_wallet_sync_status).returns(success_response({ status: "syncing" }))
    @mock_provider.expects(:get_wallet_profit_loss).never

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    refute coinstats_account.reload.average_buy_updated_today?
  end

  test "failing to read average buy prices keeps the last ones and does not fail the import" do
    coinstats_account = link_wallet("0x123abc")
    coinstats_account.update!(raw_payload: coinstats_account.raw_payload.merge("averageBuy" => { "USD" => 1500 }, "average_buy_read_at" => "2026-11-30T12:00:00.000Z"))
    stub_eth_wallet
    @mock_provider.stubs(:get_wallet_profit_loss).returns(error_response("Credits limit reached"))

    result = nil
    message = "CoinStats wallet average buy prices could not be fetched"
    assert_difference -> { DebugLogEntry.where(message: message).count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    assert result[:success]
    assert_equal 3000, coinstats_account.reload.current_balance
    assert_equal 1500, coinstats_account.average_buy_price
    refute coinstats_account.average_buy_updated_today?
  end

  test "uses bulk endpoint for multiple unique wallets and falls back on error" do
    # Create accounts with two different wallet addresses
    crypto1 = Crypto.create!
    account1 = @family.accounts.create!(
      accountable: crypto1,
      name: "Ethereum Wallet",
      balance: 0,
      currency: "USD"
    )
    coinstats_account1 = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum Wallet",
      currency: "USD",
      raw_payload: { address: "0xeth123", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account1, provider: coinstats_account1)

    crypto2 = Crypto.create!
    account2 = @family.accounts.create!(
      accountable: crypto2,
      name: "Bitcoin Wallet",
      balance: 0,
      currency: "USD"
    )
    coinstats_account2 = @coinstats_item.coinstats_accounts.create!(
      name: "Bitcoin Wallet",
      currency: "USD",
      raw_payload: { address: "bc1qbtc456", blockchain: "bitcoin" }
    )
    AccountProvider.create!(account: account2, provider: coinstats_account2)

    # Bulk endpoint returns data for both wallets
    bulk_response = [
      {
        blockchain: "ethereum",
        address: "0xeth123",
        connectionId: "ethereum",
        balances: [ { coinId: "ethereum", name: "Ethereum", amount: 2.0, price: 2500 } ]
      },
      {
        blockchain: "bitcoin",
        address: "bc1qbtc456",
        connectionId: "bitcoin",
        balances: [ { coinId: "bitcoin", name: "Bitcoin", amount: 0.1, price: 45000 } ]
      }
    ]

    @mock_provider.expects(:get_wallet_balances)
      .with("bitcoin:bc1qbtc456,ethereum:0xeth123")
      .returns(success_response(bulk_response))

    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "0xeth123", "ethereum")
      .returns([ { coinId: "ethereum", name: "Ethereum", amount: 2.0, price: 2500 } ])

    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "bc1qbtc456", "bitcoin")
      .returns([ { coinId: "bitcoin", name: "Bitcoin", amount: 0.1, price: 45000 } ])

    bulk_transactions_response = [
      {
        blockchain: "ethereum",
        address: "0xeth123",
        connectionId: "ethereum",
        transactions: []
      },
      {
        blockchain: "bitcoin",
        address: "bc1qbtc456",
        connectionId: "bitcoin",
        transactions: []
      }
    ]

    @mock_provider.expects(:get_wallet_transactions)
      .with("bitcoin:bc1qbtc456")
      .returns(success_response(bulk_transactions_response))
    @mock_provider.expects(:get_wallet_transactions)
      .with("ethereum:0xeth123")
      .returns(success_response(bulk_transactions_response))

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "0xeth123", "ethereum")
      .returns([])

    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "bc1qbtc456", "bitcoin")
      .returns([])

    importer = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider)
    result = importer.import

    assert result[:success]
    assert_equal 2, result[:accounts_updated]

    # Verify balances were updated
    coinstats_account1.reload
    coinstats_account2.reload
    assert_equal 5000.0, coinstats_account1.current_balance.to_f  # 2.0 * 2500
    assert_equal 4500.0, coinstats_account2.current_balance.to_f  # 0.1 * 45000
  end

  # DeFi / staking tests

  test "skips DeFi sync for unsupported blockchains" do
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Bitcoin Wallet",
      balance: 4500,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Bitcoin Wallet",
      currency: "USD",
      account_id: "bitcoin",
      raw_payload: { address: "bc1qbtc456", blockchain: "bitcoin" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    balance_data = [
      { coinId: "bitcoin", name: "Bitcoin", symbol: "BTC", amount: 0.1, price: 45000 }
    ]
    bulk_response = [
      { blockchain: "bitcoin", address: "bc1qbtc456", connectionId: "bitcoin", balances: balance_data }
    ]
    bulk_transactions_response = [
      { blockchain: "bitcoin", address: "bc1qbtc456", connectionId: "bitcoin", transactions: [] }
    ]

    @mock_provider.expects(:get_wallet_defi).never
    @mock_provider.expects(:get_wallet_balances)
      .with("bitcoin:bc1qbtc456")
      .returns(success_response(bulk_response))
    @mock_provider.expects(:extract_wallet_balance)
      .with(bulk_response, "bc1qbtc456", "bitcoin")
      .returns(balance_data)
    @mock_provider.expects(:get_wallet_transactions)
      .with("bitcoin:bc1qbtc456")
      .returns(success_response(bulk_transactions_response))
    @mock_provider.expects(:extract_wallet_transactions)
      .with(bulk_transactions_response, "bc1qbtc456", "bitcoin")
      .returns([])

    result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert result[:success]
    assert_equal 1, result[:accounts_updated]
    assert_equal 4500.0, coinstats_account.reload.current_balance.to_f
  end

  test "creates DeFi account with balance equal to total position value, not quantity * price" do
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Ethereum Wallet",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum (0x12...abc)",
      currency: "USD",
      account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    # DeFi response: 32 ETH staked, total position value = $70,272 (= 32 * $2196)
    # The `price` field is TotalValueDto (total position value), NOT price per token.
    defi_response = {
      protocols: [
        {
          id: "lido",
          name: "Lido",
          logo: "https://example.com/lido.png",
          investments: [
            {
              name: "Staking",
              assets: [
                {
                  title: "Deposit",
                  coinId: "ethereum",
                  symbol: "ETH",
                  amount: 32.0,
                  price: { USD: 70272.0 }  # total value, not per-token
                }
              ]
            }
          ]
        }
      ]
    }

    @mock_provider.expects(:get_wallet_defi)
      .with(address: "0x123abc", connection_id: "ethereum")
      .returns(success_response(defi_response))

    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])

    assert_difference "CoinstatsAccount.count", 1 do
      assert_difference "Account.count", 1 do
        CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
      end
    end

    defi_account = @coinstats_item.coinstats_accounts.find_by(account_id: "defi:ethereum:lido:staking:ethereum:deposit")
    assert_not_nil defi_account
    assert_equal "defi", defi_account.raw_payload["source"]
    # Balance must be the total position value ($70,272), NOT 32 * $70,272
    assert_equal 70272.0, defi_account.current_balance.to_f
    assert_equal "ETH (Lido Staking)", defi_account.name
  end

  test "a staking position's history starts when it was linked" do
    travel_to Time.zone.local(2026, 12, 1, 12)
    account = @family.accounts.create!(accountable: Crypto.create!, name: "Ethereum", balance: 1000, currency: "USD")
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum", currency: "USD", account_id: "ethereum", raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)
    @mock_provider.stubs(:get_wallet_defi).returns(success_response({ protocols: [ { id: "lido", name: "Lido", investments: [
      { name: "Staking", assets: [ { title: "Deposit", coinId: "ethereum", symbol: "ETH", amount: 32, price: { USD: 70_272 } } ] }
    ] } ] }))
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])
    import = -> { CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import }

    import.call
    position = @coinstats_item.coinstats_accounts.find_by!(wallet_address: "0x123abc")
    staking = position.account
    CoinstatsAccount::Processor.new(position).process
    Balance::Materializer.new(staking, strategy: :reverse).materialize_balances

    # The coins may have been in the wallet the day before, so they aren't counted here too.
    assert_equal [ [ Date.current, 70_272 ] ], staking.balances.order(:date).pluck(:date, :balance)
    # They come with the account: after a day at zero they would be a gain made in a day.
    period = Period.custom(start_date: Date.yesterday, end_date: Date.current)
    linked = Portfolio::DailyReturns.new(account_ids: [ staking.id ], currency: "USD", period: period).rows.last
    assert_equal [ 70_272, 0, 0 ], [ linked.composition_flow, linked.market, linked.revaluations ]

    # One linked earlier, with the default two years of history and the balance read that day.
    Account::OpeningBalanceManager.new(staking).set_opening_balance(balance: 70_272, date: Date.current - 2.years)
    CoinstatsAccount::Processor.new(position).process
    import.call
    staking = Account.find(staking.id)
    assert_equal [ Date.yesterday, 70_272 ], [ staking.opening_anchor_date, staking.opening_anchor_balance ]

    # One dated in a time zone a day behind, where its first balance was read a day earlier.
    Account::OpeningBalanceManager.new(staking).set_opening_balance(balance: 70_272, date: Date.current - 2.years - 1.day)
    staking.valuations.current_anchor.sole.entry.update!(date: Date.yesterday)
    import.call
    staking = Account.find(staking.id)
    assert_equal [ Date.current - 2, 70_272 ], [ staking.opening_anchor_date, staking.opening_anchor_balance ]

    # One whose opening date the user picked.
    Account::OpeningBalanceManager.new(staking).set_opening_balance(balance: 50_000, date: Date.current - 90)
    import.call
    assert_equal Date.current - 90, Account.find(staking.id).opening_anchor_date
  end

  test "zeros out DeFi account when staking position is no longer active" do
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Ethereum Wallet",
      balance: 1000,
      currency: "USD"
    )
    wallet_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum (0x12...abc)",
      currency: "USD",
      account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: wallet_account)

    # Existing DeFi account from a previous sync
    defi_crypto = Crypto.create!
    defi_linked_account = @family.accounts.create!(
      accountable: defi_crypto,
      name: "ETH (Lido Staking)",
      balance: 70272,
      currency: "USD"
    )
    defi_account = @coinstats_item.coinstats_accounts.create!(
      name: "ETH (Lido Staking)",
      currency: "USD",
      account_id: "defi:ethereum:lido:staking:ethereum:deposit",
      wallet_address: "0x123abc",
      current_balance: 70272,
      raw_payload: {
        source: "defi",
        address: "0x123abc",
        blockchain: "ethereum",
        protocol_id: "lido",
        amount: 32.0,
        balance: 70272.0
      }
    )
    AccountProvider.create!(account: defi_linked_account, provider: defi_account)

    # DeFi response returns empty — position has been fully unstaked
    @mock_provider.expects(:get_wallet_defi)
      .with(address: "0x123abc", connection_id: "ethereum")
      .returns(success_response({ protocols: [] }))

    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    defi_account.reload
    assert_equal 0.0, defi_account.current_balance.to_f
  end

  test "defi accounts are skipped in wallet update loop" do
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Ethereum Wallet",
      balance: 1000,
      currency: "USD"
    )
    wallet_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum",
      currency: "USD",
      account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: wallet_account)

    defi_crypto = Crypto.create!
    defi_linked_account = @family.accounts.create!(
      accountable: defi_crypto,
      name: "ETH (Lido Staking)",
      balance: 1000,
      currency: "USD"
    )
    defi_account = @coinstats_item.coinstats_accounts.create!(
      name: "ETH (Lido Staking)",
      currency: "USD",
      account_id: "defi:ethereum:lido:staking:ethereum:deposit",
      wallet_address: "0x123abc",
      current_balance: 1000,
      raw_payload: {
        source: "defi",
        address: "0x123abc",
        blockchain: "ethereum",
        amount: 0.5,
        balance: 1000.0
      }
    )
    AccountProvider.create!(account: defi_linked_account, provider: defi_account)

    # get_wallet_defi called once (for the one wallet), get_wallet_balances/transactions only
    # called once despite two linked accounts (DeFi account excluded from wallet fetch)
    @mock_provider.expects(:get_wallet_defi)
      .with(address: "0x123abc", connection_id: "ethereum")
      .once
      .returns(success_response({ protocols: [] }))

    @mock_provider.expects(:get_wallet_balances).with("ethereum:0x123abc").once
      .returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.expects(:get_wallet_transactions).with("ethereum:0x123abc").once
      .returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])

    result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    assert result[:success]
  end

  test "propagates DeFi sync failure into accounts_failed count" do
    full_address = "0x1234567890abcdef1234567890abcdef12345678"
    crypto = Crypto.create!
    account = @family.accounts.create!(
      accountable: crypto,
      name: "Ethereum Wallet",
      balance: 1000,
      currency: "USD"
    )
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum",
      currency: "USD",
      account_id: "ethereum",
      raw_payload: { address: full_address, blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    @mock_provider.expects(:get_wallet_defi)
      .with(address: full_address, connection_id: "ethereum")
      .raises(Provider::Coinstats::Error.new("DeFi endpoint unavailable"))

    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])

    result = nil
    message = "CoinStats DeFi positions could not be fully refreshed; some positions may be out of date"
    assert_difference -> { DebugLogEntry.where(message: message).count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    # Wallet account still updated, but DeFi failure is counted
    assert_equal 1, result[:accounts_failed]
    refute result[:success]
    assert_equal [ "ethereum:0x1234...5678" ], result[:defi_failed_wallets]

    entry = DebugLogEntry.find_by!(message: message)
    assert_equal "warn", entry.level
    assert_equal "coinstats", entry.provider_key
    assert_equal @family.id, entry.family_id
    assert_equal "ethereum:0x1234...5678", entry.metadata["wallet"]
    assert_not_includes result[:defi_failed_wallets].join, full_address
    assert_not_includes entry.metadata.to_json, full_address
  end

  test "unexpected DeFi crash is reported as a failure, not a success" do
    full_address = "0x1234567890abcdef1234567890abcdef12345678"
    crypto = Crypto.create!
    account = @family.accounts.create!(accountable: crypto, name: "Ethereum Wallet", balance: 0, currency: "USD")
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum", currency: "USD", account_id: "ethereum",
      raw_payload: { address: full_address, blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    CoinstatsItem::DefiAccountManager.any_instance.stubs(:sync_wallet!).raises(RuntimeError, "boom")
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])

    result = nil
    assert_difference -> { DebugLogEntry.where(message: "CoinStats DeFi sync failed unexpectedly").count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    refute result[:success]
    assert_equal 1, result[:accounts_failed]

    entry = DebugLogEntry.find_by!(message: "CoinStats DeFi sync failed unexpectedly")
    assert_equal "provider_sync_error", entry.category
    assert_equal "error", entry.level
    assert_equal "coinstats", entry.provider_key
    assert_equal @family.id, entry.family_id
    assert_equal "wallet_sync", entry.metadata["stage"]
    assert_equal [ "ethereum:0x1234...5678" ], entry.metadata["wallets"]
    assert_equal [ "ethereum:0x1234...5678" ], result[:defi_failed_wallets]
    assert_not_includes entry.metadata.to_json, full_address
    assert_equal "RuntimeError", entry.metadata["error_class"]
  end

  test "DeFi wallet discovery crash is reported as a failure, not a success" do
    crypto = Crypto.create!
    account = @family.accounts.create!(accountable: crypto, name: "Ethereum Wallet", balance: 0, currency: "USD")
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum", currency: "USD", account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)

    defi_linked_account = @family.accounts.create!(accountable: Crypto.create!, name: "ETH (Lido Staking)", balance: 100, currency: "USD")
    defi_account = @coinstats_item.coinstats_accounts.create!(
      name: "ETH (Lido Staking)", currency: "USD", account_id: "defi:ethereum:lido:staking:ethereum:deposit",
      wallet_address: "0x123abc", current_balance: 100,
      raw_payload: { source: "defi", address: "0x123abc", blockchain: "ethereum", protocol_id: "lido" }
    )
    AccountProvider.create!(account: defi_linked_account, provider: defi_account)

    CoinstatsItem::Importer.any_instance.stubs(:defi_supported_blockchain?).raises(RuntimeError, "boom")
    CoinstatsItem::DefiAccountManager.any_instance.expects(:sync_wallet!).never
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])

    result = nil
    assert_difference -> { DebugLogEntry.where(message: "CoinStats DeFi sync failed unexpectedly").count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    refute result[:success]
    assert_equal 1, result[:accounts_failed]
    assert_equal 1, result[:accounts_updated], "only the wallet account should be reported as updated"
    assert result[:defi_refresh_failed]
    assert_empty result[:defi_failed_wallets]

    entry = DebugLogEntry.find_by!(message: "CoinStats DeFi sync failed unexpectedly")
    assert_equal "wallet_discovery", entry.metadata["stage"]
    assert_nil entry.metadata["wallets"]
  end

  test "invalid DeFi response keeps existing DeFi positions" do
    crypto = Crypto.create!
    account = @family.accounts.create!(accountable: crypto, name: "Ethereum Wallet", balance: 0, currency: "USD")
    wallet = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum", currency: "USD", account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: account, provider: wallet)

    defi_local = @family.accounts.create!(accountable: Crypto.create!, name: "ETH (Lido Staking)", balance: 70_272, currency: "USD")
    defi_account = @coinstats_item.coinstats_accounts.create!(
      name: "ETH (Lido Staking)", currency: "USD", account_id: "defi:ethereum:lido:staking:ethereum:deposit",
      wallet_address: "0x123abc", current_balance: 70_272,
      raw_payload: { source: "defi", address: "0x123abc", blockchain: "ethereum", amount: 32, balance: 70_272 }
    )
    AccountProvider.create!(account: defi_local, provider: defi_account)

    @mock_provider.stubs(:get_wallet_defi).returns(success_response({ message: "temporarily unavailable for test_api_key_123", requestId: "req-test", authorization: "Bearer abcdef123456" }))
    @mock_provider.stubs(:get_wallet_balances).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_transactions).returns([])

    result = nil
    assert_difference -> { DebugLogEntry.where(message: "CoinStats DeFi response has no protocols array; existing positions preserved").count }, 1 do
      result = CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
    end

    assert_equal 70_272.0, defi_account.reload.current_balance.to_f
    refute result[:success]
    entry = DebugLogEntry.find_by!(message: "CoinStats DeFi response has no protocols array; existing positions preserved")
    assert_equal "coinstats", entry.provider_key
    assert_equal @family, entry.family
    assert_equal %w[message requestId authorization], entry.metadata["response_keys"]
    assert_includes entry.metadata["response_excerpt"], "temporarily unavailable"
    assert_includes entry.metadata["response_excerpt"], "req-test"
    refute_includes entry.metadata["response_excerpt"], "test_api_key_123"
    refute_includes entry.metadata["response_excerpt"], "abcdef123456"
  end

  test "skips wallets whose accounts are all disabled" do
    active_local = @family.accounts.create!(accountable: Crypto.create!, name: "Active", balance: 0, currency: "USD")
    active = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum", currency: "USD", account_id: "ethereum",
      raw_payload: { address: "0xactive", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: active_local, provider: active)

    disabled_local = @family.accounts.create!(accountable: Crypto.create!, name: "Disabled", balance: 0, currency: "USD")
    disabled = @coinstats_item.coinstats_accounts.create!(
      name: "Chainlink", currency: "USD", account_id: "chainlink",
      raw_payload: { address: "0xdisabled", blockchain: "ethereum" }
    )
    AccountProvider.create!(account: disabled_local, provider: disabled)
    disabled_local.disable!

    @mock_provider.expects(:get_wallet_defi).with(address: "0xactive", connection_id: "ethereum").returns(success_response({ protocols: [] }))
    @mock_provider.expects(:get_wallet_defi).with(address: "0xdisabled", connection_id: "ethereum").never
    @mock_provider.expects(:get_wallet_balances).with("ethereum:0xactive").returns(success_response([]))
    @mock_provider.expects(:get_wallet_transactions).with("ethereum:0xactive").returns(success_response([]))
    @mock_provider.stubs(:extract_wallet_balance).returns([])
    @mock_provider.stubs(:extract_wallet_transactions).returns([])

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import
  end

  test "stores transactions that only cost a coin its network fee and keeps how far back its prices go" do
    account = @family.accounts.create!(accountable: Crypto.create!, name: "Ethereum", balance: 0, currency: "USD")
    coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Ethereum", currency: "USD", account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum", price_history_from: "2025-01-14" }
    )
    AccountProvider.create!(account: account, provider: coinstats_account)
    token_item = { coin: { id: "usd-coin", symbol: "USDC" }, count: -100, totalWorth: 100 }
    transactions = [ "ethereum", "matic-network" ].map do |fee_coin|
      {
        type: "Sent", date: "2025-01-15T10:00:00.000Z", hash: { id: "0x#{fee_coin}" },
        fee: { coin: { id: fee_coin, symbol: "ETH" }, count: 0.01, totalWorth: 20 },
        transactions: [ { action: "Sent", items: [ token_item ] } ]
      }
    end
    balances = [ { coinId: "ethereum", name: "Ethereum", symbol: "ETH", amount: 1, price: 2000 } ]
    wallet = { blockchain: "ethereum", address: "0x123abc", connectionId: "ethereum" }

    @mock_provider.stubs(:get_wallet_balances).returns(success_response([ wallet.merge(balances: balances) ]))
    @mock_provider.stubs(:extract_wallet_balance).returns(balances)
    @mock_provider.stubs(:get_wallet_transactions).returns(success_response([ wallet.merge(transactions: transactions) ]))
    @mock_provider.stubs(:extract_wallet_transactions).returns(transactions)

    CoinstatsItem::Importer.new(@coinstats_item, coinstats_provider: @mock_provider).import

    coinstats_account.reload
    assert_equal [ "0xethereum" ], coinstats_account.raw_transactions_payload.map { |transaction| transaction.dig("hash", "id") }
    assert_equal "2025-01-14", coinstats_account.raw_payload["price_history_from"]
  end
end
