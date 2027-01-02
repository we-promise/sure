# frozen_string_literal: true

require "test_helper"

class Onchain::CardanoAdapterTest < ActiveSupport::TestCase
  BASE_ADDRESS = "addr1qx6ex5ks9fmd25mqkklaks9f9pwkjkfnkj2xfxyyckx9k6fe00cle3egsjr68zjrs0hyv59htdgplqjma36evhelwk7sml4hst"
  STAKE_ADDRESS = "stake1uyuhhu0ucu5gfpar3fpc8mjx2zm4k5qlsfd7cavktulht0gep0qyf"
  # Another receive address of a wallet whose stake address Koios documents.
  OTHER_BASE_ADDRESS = "addr1q84cv6rqxn03n2e5v7st8zz26wlgtjp3ff0emnk0f92k8dsxd4gaypy3nndq60wzhhs3lfyjgxpvjq7djwd7rr4avr0qu0ydst"
  OTHER_STAKE_ADDRESS = "stake1uyrx65wjqjgeeksd8hptmcgl5jfyrqkfq0xe8xlp367kphsckq250"
  ACCOUNT_SELECT = { select: "stake_address,utxo,rewards_available" }.freeze
  ENTERPRISE_ADDRESS = "addr1vyesvp48ywavdj666v64zjht007vsdw3z8jjjjmha63m7ds3mcg2c"

  setup do
    @adapter = Onchain::Chains.adapter_for(Onchain::Chains::CARDANO)
  end

  test "accepts base, stake and enterprise addresses" do
    [ BASE_ADDRESS, STAKE_ADDRESS, OTHER_BASE_ADDRESS, ENTERPRISE_ADDRESS, " #{BASE_ADDRESS} ", BASE_ADDRESS.upcase ].each do |address|
      assert @adapter.valid_address?(address), "#{address.inspect} should be accepted"
    end
  end

  test "rejects malformed, testnet and Byron addresses without making a network call" do
    [
      "",
      BASE_ADDRESS.sub(/.\z/) { |char| char == "t" ? "q" : "t" }, # broken checksum
      BASE_ADDRESS.chop,
      "addr_test1qz2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzer3jcu5d8ps7zex2k2xt3uqxgjqnnj83ws8lhrn648jjxtwq2ytjqp",
      "stake_test1uqehkck0lajq8gr28t9uxnuvgcqrc6070x3k9r8048z8y5gssrtvn",
      "Ae2tdPwUPEZFRbyhz3cpfC2CumGzNkFBN2L42rcUc2yjQpEkxDbkPodpMAi",
      "DdzFFzCqrhsrcTVhLygT24QwTnNqQqQ8mZrq5jykUzMveU26sxaH529kMpo7VhPrt5pwW3dXeB2k3EEvKcNBRmzCfcQ7dTkyGzTs658C",
      "cosmos1qypqxpq9qcrsszg2pvxq6rs0zqg3yyc5lzv7xu",
      "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq",
      # A stake address under the addr prefix.
      Onchain::CardanoAddress.encode("addr", Onchain::CardanoAddress.new(STAKE_ADDRESS).bytes)
    ].each do |address|
      assert_not @adapter.valid_address?(address), "#{address.inspect} should be rejected"
    end
  end

  test "no other chain claims a Cardano address" do
    [ BASE_ADDRESS, STAKE_ADDRESS, ENTERPRISE_ADDRESS ].each do |address|
      assert_equal [ Onchain::Chains::CARDANO ], Onchain::Chains.matching(address).map(&:key)
    end
  end

  test "a base address is linked as its stake account" do
    assert_equal STAKE_ADDRESS, @adapter.canonical_address(" #{BASE_ADDRESS} ")
    assert_equal STAKE_ADDRESS, @adapter.canonical_address(BASE_ADDRESS.upcase)
    assert_equal OTHER_STAKE_ADDRESS, @adapter.canonical_address(OTHER_BASE_ADDRESS)
    assert_equal STAKE_ADDRESS, @adapter.canonical_address(STAKE_ADDRESS)
    assert_equal ENTERPRISE_ADDRESS, @adapter.canonical_address(ENTERPRISE_ADDRESS)
  end

  # CIP-19 test vectors: base addresses of types 0 to 3, and an address of each
  # kind that carries no stake key.
  test "every base address type resolves to its key or script stake address" do
    key_stake = "stake1uyehkck0lajq8gr28t9uxnuvgcqrc6070x3k9r8048z8y5gh6ffgw"
    script_stake = "stake178phkx6acpnf78fuvxn0mkew3l0fd058hzquvz7w36x4gtcccycj5"

    {
      "addr1qx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzer3n0d3vllmyqwsx5wktcd8cc3sq835lu7drv2xwl2wywfgse35a3x" => key_stake,
      "addr1z8phkx6acpnf78fuvxn0mkew3l0fd058hzquvz7w36x4gten0d3vllmyqwsx5wktcd8cc3sq835lu7drv2xwl2wywfgs9yc0hh" => key_stake,
      "addr1yx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzerkr0vd4msrxnuwnccdxlhdjar77j6lg0wypcc9uar5d2shs2z78ve" => script_stake,
      "addr1x8phkx6acpnf78fuvxn0mkew3l0fd058hzquvz7w36x4gt7r0vd4msrxnuwnccdxlhdjar77j6lg0wypcc9uar5d2shskhj42g" => script_stake,
      "addr1gx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzer5pnz75xxcrzqf96k" => nil,
      "addr1vx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzers66hrl8" => nil,
      "addr1w8phkx6acpnf78fuvxn0mkew3l0fd058hzquvz7w36x4gtcyjy7wx" => nil,
      script_stake => nil
    }.each do |address, stake_address|
      assert @adapter.valid_address?(address), "#{address} should be accepted"
      assert_equal stake_address || address, @adapter.canonical_address(address)
    end
  end

  test "balance is the stake account total, in ADA, with no history" do
    stub_account(STAKE_ADDRESS, total_balance: "1063082077903")

    snapshot = @adapter.fetch_snapshot(BASE_ADDRESS)

    asset = snapshot.assets.sole
    assert asset.native?
    assert_equal "ADA", asset.symbol
    assert_equal 6, asset.decimals
    assert_equal BigDecimal("1063082.077903"), asset.quantity
    assert_empty snapshot.movements
  end

  test "a stake key never seen on chain is an empty wallet" do
    stub_koios("account_info", { _stake_addresses: [ STAKE_ADDRESS ] }, [], query: ACCOUNT_SELECT)

    assert_equal 0, @adapter.fetch_snapshot(STAKE_ADDRESS).assets.sole.quantity
  end

  test "an address without a stake key is read on its own" do
    stub_koios("address_info", { _addresses: [ ENTERPRISE_ADDRESS ] },
               [ { "address" => ENTERPRISE_ADDRESS, "balance" => "65717678126" } ], query: { select: "address,balance" })

    assert_equal BigDecimal("65717.678126"), @adapter.fetch_snapshot(ENTERPRISE_ADDRESS).assets.sole.quantity
  end

  test "a malformed balance is not read as zero" do
    stub_account(STAKE_ADDRESS, total_balance: nil)

    assert_raises Onchain::Chains::UnreachableError do
      @adapter.fetch_snapshot(STAKE_ADDRESS)
    end
  end

  test "a balance is the UTxOs plus the rewards not yet withdrawn" do
    stub_account(STAKE_ADDRESS, total_balance: "1000000", rewards: "250000")

    assert_equal BigDecimal("1.25"), @adapter.fetch_snapshot(STAKE_ADDRESS).assets.sole.quantity
  end

  test "a governance refund counts the same before and after it is withdrawn" do
    stub_account(STAKE_ADDRESS, total_balance: "0", rewards: "500000000")
    before = @adapter.fetch_snapshot(STAKE_ADDRESS).assets.sole.quantity

    WebMock.reset!
    stub_account(STAKE_ADDRESS, total_balance: "500000000", rewards: "0")
    after = @adapter.fetch_snapshot(STAKE_ADDRESS).assets.sole.quantity

    assert_equal BigDecimal("500"), before
    assert_equal before, after
  end

  test "rows that are not the requested address are not an empty wallet" do
    stub_koios("account_info", { _stake_addresses: [ STAKE_ADDRESS ] }, [ {} ], query: ACCOUNT_SELECT)

    assert_raises Onchain::Chains::UnreachableError do
      @adapter.fetch_snapshot(STAKE_ADDRESS)
    end
  end

  test "accepts the CIP-19 pointer addresses" do
    [ "addr1gx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzer5pnz75xxcrzqf96k",
      "addr128phkx6acpnf78fuvxn0mkew3l0fd058hzquvz7w36x4gtupnz75xxcrtw79hu" ].each do |address|
      assert @adapter.valid_address?(address), "#{address} should be accepted"
    end
  end

  test "rejects a pointer address whose integers are truncated or followed by extra bytes" do
    payment = [ 0x41 ] + [ 0 ] * 28
    [ payment + [ 0x80, 0x80, 0x80 ], payment + [ 0, 0 ], payment + [ 0, 0, 0, 0 ], payment + [ 0, 0x81 ] ].each do |bytes|
      assert_not @adapter.valid_address?(Onchain::CardanoAddress.encode("addr", bytes)), "#{bytes.inspect} should be rejected"
    end
    assert @adapter.valid_address?(Onchain::CardanoAddress.encode("addr", payment + [ 0, 0, 0 ]))
    assert @adapter.valid_address?(Onchain::CardanoAddress.encode("addr", payment + [ 0x81, 0x00, 0, 0 ]))
  end

  test "an unexpected body is reported as unreachable" do
    stub_request(:post, "#{Provider::Koios.base_url}/account_info").with(query: ACCOUNT_SELECT)
      .to_return(status: 200, body: { "message" => "oops" }.to_json, headers: { "Content-Type" => "application/json" })

    assert_raises Onchain::Chains::UnreachableError do
      @adapter.fetch_snapshot(STAKE_ADDRESS)
    end
  end

  test "fetch_snapshot refuses a malformed address before any request" do
    error = assert_raises(Onchain::Chains::Error) { @adapter.fetch_snapshot("not-an-address") }
    assert_not_kind_of Onchain::Chains::UnreachableError, error
  end

  test "a timed-out Koios is reported as unreachable" do
    stub_request(:post, "#{Provider::Koios.base_url}/account_info").with(query: ACCOUNT_SELECT).to_timeout

    assert_raises Onchain::Chains::UnreachableError do
      @adapter.fetch_snapshot(STAKE_ADDRESS)
    end
  end

  test "a Koios that keeps throttling is reported as rate limited" do
    Provider::Koios.any_instance.stubs(:sleep)
    stub_request(:post, "#{Provider::Koios.base_url}/account_info").with(query: ACCOUNT_SELECT).to_return(status: 429)

    assert_raises Onchain::Chains::RateLimitedError do
      @adapter.fetch_snapshot(STAKE_ADDRESS)
    end
  end

  private
    def stub_account(stake_address, total_balance:, rewards: "0")
      stub_koios("account_info", { _stake_addresses: [ stake_address ] }, [
        { "stake_address" => stake_address, "utxo" => total_balance, "rewards_available" => rewards }
      ], query: ACCOUNT_SELECT)
    end

    def stub_koios(path, body, response, query: {})
      stub_request(:post, "#{Provider::Koios.base_url}/#{path}")
        .with(body: body.to_json, query: query)
        .to_return(status: 200, body: response.to_json, headers: { "Content-Type" => "application/json" })
    end
end
