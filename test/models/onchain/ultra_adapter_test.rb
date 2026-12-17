# frozen_string_literal: true

require "test_helper"

class Onchain::UltraAdapterTest < ActiveSupport::TestCase
  ACCOUNT = "aa1aa2cg3ct4"
  NODE = Onchain::UltraAdapter::DEFAULT_NODE_URL
  HISTORY = Onchain::UltraAdapter::DEFAULT_HISTORY_URL

  setup do
    @adapter = Onchain::Chains.adapter_for(Onchain::Chains::ULTRA)
    Provider::Antelope.any_instance.stubs(:sleep)
    stub_price(0.0007)
  end

  test "accepts an Antelope account name" do
    [ ACCOUNT, " #{ACCOUNT} ", "Aa1aa2cg3ct4", "eosio.token", "ultra" ].each do |name|
      assert @adapter.valid_address?(name), "#{name.inspect} should be accepted"
    end
  end

  test "rejects what is not an account name without making a network call" do
    [
      "",
      "aa1aa2cg3ct45",                              # 13 characters
      "aa1aa2cg3ct6",                               # 6 to 9 are not in the alphabet
      "aa1aa2cg3ct.",                               # ends with a dot
      "aa1-aa2cg3c",
      "0x52908400098527886E0F7030069857D2E4169EE7", # an EVM address
      "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"          # a Bitcoin address
    ].each do |address|
      assert_not @adapter.valid_address?(address), "#{address.inspect} should be rejected"
    end
  end

  test "no other chain claims an account name" do
    assert_equal [ Onchain::Chains::ULTRA ], Onchain::Chains.matching(ACCOUNT).map(&:key)
    assert_equal [ Onchain::Chains::ULTRA ], Onchain::Chains.matching("eosio.token").map(&:key)
  end

  test "an account name is canonically lowercase" do
    assert_equal ACCOUNT, @adapter.canonical_address(" AA1AA2CG3CT4 ")
  end

  test "balance is liquid plus staked plus refunding UOS, priced from DefiLlama" do
    stub_account(liquid: "2572.47370000 UOS", refund: "1.00000000 UOS")
    stub_delegations("0.02000000 UOS", "3.00000000 UOS")
    stub_transfers([])

    snapshot = @adapter.fetch_snapshot(ACCOUNT)

    asset = snapshot.assets.sole
    assert asset.native?
    assert_equal "UOS", asset.symbol
    assert_equal 8, asset.decimals
    assert_equal BigDecimal("2576.4937"), asset.quantity
    assert_equal BigDecimal("0.0007"), asset.usd_price
    assert_empty snapshot.movements
    assert_not snapshot.history_truncated?
  end

  test "an account that never held UOS has a zero balance" do
    stub_account(liquid: nil)
    stub_delegations
    stub_transfers([])

    assert_equal 0, @adapter.fetch_snapshot(ACCOUNT).assets.sole.quantity
  end

  test "reads UOS transfers, leaving out staking moves and other tokens" do
    stub_account(liquid: "44.60858124 UOS")
    stub_delegations("0.02000000 UOS")
    stub_transfers([
      transfer(id: "a", sequence: 7, from: ACCOUNT, to: "eosio.ram", quantity: "0.01120347 UOS", at: "2022-08-18T07:26:22.000"),
      transfer(id: "b", sequence: 6, from: ACCOUNT, to: "eosio.stake", quantity: "0.01000000 UOS", at: "2022-08-18T07:24:20.500"),
      transfer(id: "c", sequence: 5, from: "eosio.stake", to: ACCOUNT, quantity: "0.01000000 UOS", at: "2022-08-18T07:20:00.000"),
      transfer(id: "d", sequence: 4, from: ACCOUNT, to: "someone1", quantity: "5.00000000 ABC", at: "2022-08-18T07:10:00.000"),
      transfer(id: "e", sequence: 3, from: "uf1xw2kl3xe4", to: ACCOUNT, quantity: "50.00000000 UOS", at: "2022-08-17T18:31:23.000"),
      transfer(id: "e", sequence: 3, from: "uf1xw2kl3xe4", to: ACCOUNT, quantity: "50.00000000 UOS", at: "2022-08-17T18:31:23.000"),
      transfer(id: "f", sequence: 2, from: "other1", to: "other2", quantity: "1.00000000 UOS", at: "2022-08-17T18:00:00.000"),
      transfer(id: "g", sequence: 1, from: "fake.token", to: ACCOUNT, quantity: "9.00000000 UOS", at: "2022-08-17T17:00:00.000", contract: "fake.token")
    ])

    movements = @adapter.fetch_snapshot(ACCOUNT).movements

    assert_equal [ "a-7", "e-3" ], movements.map(&:external_id)
    assert_equal [ BigDecimal("-0.01120347"), BigDecimal("50") ], movements.map(&:amount)
    assert movements.all? { |movement| movement.symbol == "UOS" && movement.contract.nil? }
    assert_equal Date.new(2022, 8, 17), movements.last.date
  end

  test "history beyond the page budget is reported as truncated" do
    stub_account(liquid: "1.00000000 UOS")
    stub_delegations
    full_page = Array.new(Provider::Antelope::PAGE_SIZE) do |index|
      transfer(id: "t#{index}", sequence: index, from: "someone1", to: ACCOUNT, quantity: "1.00000000 UOS", at: "2024-01-01T00:00:00.000")
    end
    stub_transfers(full_page)

    with_env_overrides("ONCHAIN_HISTORY_MAX_PAGES" => "1") do
      snapshot = Onchain::Chains.adapter_for(Onchain::Chains::ULTRA).fetch_snapshot(ACCOUNT)

      assert snapshot.history_truncated?
      assert_equal Provider::Antelope::PAGE_SIZE, snapshot.movements.size
    end
  end

  test "an unavailable indexer keeps the balance and flags the history" do
    stub_account(liquid: "1.00000000 UOS")
    stub_delegations
    stub_request(:get, %r{\A#{HISTORY}/v2/history/get_actions}).to_return(status: 503)

    snapshot = @adapter.fetch_snapshot(ACCOUNT)

    assert_equal 1, snapshot.assets.sole.quantity
    assert_empty snapshot.movements
    assert snapshot.history_truncated?
  end

  test "a missing price does not cost the balance" do
    stub_request(:get, %r{\Ahttps://coins\.llama\.fi/prices/current/}).to_return(status: 500)
    stub_account(liquid: "1.00000000 UOS")
    stub_delegations
    stub_transfers([])

    asset = @adapter.fetch_snapshot(ACCOUNT).assets.sole

    assert_equal 1, asset.quantity
    assert_nil asset.usd_price
    assert DebugLogEntry.exists?(provider_key: "onchain_wallet", message: "Could not read the UOS price: Provider::DefiLlama::ApiError")
  end

  test "a stake made between the reads is not counted twice" do
    stake_moving = { account_name: ACCOUNT, core_liquid_balance: "100.00000000 UOS", refund_request: nil }
    stake_moved = stake_moving.merge(core_liquid_balance: "90.00000000 UOS")
    stub_request(:post, "#{NODE}/v1/chain/get_account")
      .to_return(json(stake_moving), json(stake_moved), json(stake_moved), json(stake_moved))
    stub_delegations("10.00000000 UOS")
    stub_transfers([])

    assert_equal 100, @adapter.fetch_snapshot(ACCOUNT).assets.sole.quantity
  end

  test "a stake that lands between two reads of the delegations is not half counted" do
    stub_account(liquid: "100.00000000 UOS")
    delegations = ->(*weights) { json({ rows: weights.map { |weight| { from: ACCOUNT, to: ACCOUNT, power_weight: weight } }, more: false }) }
    stub_request(:post, "#{NODE}/v1/chain/get_table_rows")
      .to_return(delegations.call("10.00000000 UOS"), delegations.call("20.00000000 UOS"),
                 delegations.call("20.00000000 UOS"), delegations.call("20.00000000 UOS"))
    stub_transfers([])

    assert_equal 120, @adapter.fetch_snapshot(ACCOUNT).assets.sole.quantity
  end

  test "a change across delegation pages is caught by the last account read" do
    # Both pages read the same twice, but an unstake landed after the second
    # pass: the rows already show it, the first two account reads do not.
    account = ->(refund) { json({ account_name: ACCOUNT, core_liquid_balance: "100.00000000 UOS", refund_request: refund && { owner: ACCOUNT, power_amount: refund } }) }
    stub_request(:post, "#{NODE}/v1/chain/get_account")
      .to_return(account.call(nil), account.call(nil), account.call("10.00000000 UOS"))
    first_page = json({ rows: [ { from: ACCOUNT, to: "receiver1", power_weight: "10.00000000 UOS" } ], more: true, next_key: "receiver2" })
    second_page = json({ rows: [ { from: ACCOUNT, to: "receiver2", power_weight: "20.00000000 UOS" } ], more: false })
    stub_request(:post, "#{NODE}/v1/chain/get_table_rows").to_return(*([ first_page, second_page ] * 4))
    stub_transfers([])

    assert_equal 140, @adapter.fetch_snapshot(ACCOUNT).assets.sole.quantity
  end

  test "an account that keeps changing is reported unreachable" do
    changing = ->(liquid) { json({ account_name: ACCOUNT, core_liquid_balance: "#{liquid}.00000000 UOS", refund_request: nil }) }
    stub_request(:post, "#{NODE}/v1/chain/get_account").to_return(*(1..6).map { |n| changing.call(n) })
    stub_delegations("10.00000000 UOS")

    assert_raises(Onchain::Chains::UnreachableError) { @adapter.fetch_snapshot(ACCOUNT) }
  end

  test "a malformed amount is not read as a number" do
    stub_account(liquid: "2572.4737 EOS")
    stub_delegations
    stub_transfers([])

    assert_raises(Onchain::Chains::UnreachableError) { @adapter.fetch_snapshot(ACCOUNT) }
  end

  test "an account the node does not know is reported as such, not as unreachable" do
    stub_request(:post, "#{NODE}/v1/chain/get_account").to_return(
      status: 400,
      headers: { "Content-Type" => "application/json" },
      body: { code: 400, message: "Account lookup", error: { code: 3060002, name: "account_query_exception" } }.to_json
    )

    error = assert_raises(Onchain::Chains::Error) { @adapter.fetch_snapshot(ACCOUNT) }
    assert_not_kind_of Onchain::Chains::UnreachableError, error
    assert_equal "Ultra account not found", error.message
  end

  test "fetch_snapshot refuses a malformed name before any request" do
    assert_raises(Onchain::Chains::Error) { @adapter.fetch_snapshot("not-an-account") }
  end

  test "a failing node is reported as unreachable" do
    stub_request(:post, "#{NODE}/v1/chain/get_account").to_return(status: 502)

    assert_raises(Onchain::Chains::UnreachableError) { @adapter.fetch_snapshot(ACCOUNT) }
  end

  test "a node that keeps throttling is reported as rate limited" do
    stub_request(:post, "#{NODE}/v1/chain/get_account").to_return(status: 429)

    assert_raises(Onchain::Chains::RateLimitedError) { @adapter.fetch_snapshot(ACCOUNT) }
  end

  test "the node and the indexer can be overridden" do
    with_env_overrides("ULTRA_API_URL" => "https://node.example.test/", "ULTRA_HYPERION_URL" => "https://history.example.test") do
      stub_request(:post, "https://node.example.test/v1/chain/get_account")
        .to_return(json({ account_name: ACCOUNT, core_liquid_balance: "1.00000000 UOS", refund_request: nil }))
      stub_request(:post, "https://node.example.test/v1/chain/get_table_rows").to_return(json({ rows: [], more: false }))
      stub_request(:get, %r{\Ahttps://history\.example\.test/v2/history/get_actions}).to_return(json({ actions: [] }))

      assert_equal 1, Onchain::Chains.adapter_for(Onchain::Chains::ULTRA).fetch_snapshot(ACCOUNT).assets.sole.quantity
    end
  end

  private
    def json(body)
      { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
    end

    def stub_price(price)
      stub_request(:get, %r{\Ahttps://coins\.llama\.fi/prices/current/coingecko(:|%3A)ultra}).to_return(
        json({ coins: { "coingecko:ultra" => { price: price, symbol: "UOS", confidence: 0.99 } } })
      )
    end

    def stub_account(liquid:, refund: nil)
      # The node leaves core_liquid_balance out when there is none, but always
      # answers refund_request, null when nothing is being unstaked.
      body = { account_name: ACCOUNT, refund_request: refund && { owner: ACCOUNT, request_time: "2026-12-01T00:00:00", power_amount: refund } }
      body[:core_liquid_balance] = liquid if liquid

      stub_request(:post, "#{NODE}/v1/chain/get_account")
        .with(body: { account_name: ACCOUNT }.to_json)
        .to_return(json(body))
    end

    def stub_delegations(*weights)
      stub_request(:post, "#{NODE}/v1/chain/get_table_rows")
        .with(body: hash_including("code" => "eosio", "scope" => ACCOUNT, "table" => "delband"))
        .to_return(json({ rows: weights.map { |weight| { from: ACCOUNT, to: ACCOUNT, power_weight: weight } }, more: false }))
    end

    def stub_transfers(actions)
      stub_request(:get, %r{\A#{HISTORY}/v2/history/get_actions})
        .with(query: hash_including("account" => ACCOUNT, "filter" => "eosio.token:transfer"))
        .to_return(json({ total: { value: actions.size }, actions: actions }))
    end

    def transfer(id:, sequence:, from:, to:, quantity:, at:, contract: "eosio.token")
      {
        "@timestamp" => at,
        "trx_id" => id,
        "global_sequence" => sequence,
        "act" => { "account" => contract, "name" => "transfer", "data" => { "from" => from, "to" => to, "quantity" => quantity, "memo" => "" } }
      }
    end
end
