require "test_helper"

class CoinstatsItem::DefiAccountManagerTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @coinstats_item = CoinstatsItem.create!(family: @family, name: "CoinStats", api_key: "test_api_key_123")
    @provider = mock("Provider::Coinstats")
    @provider.stubs(:get_wallet_defi).returns(defi_response([ 100, 200, 300 ]))
  end

  test "converts every asset with one rate lookup" do
    @family.update!(currency: "EUR")
    ExchangeRate.expects(:find_or_fetch_rate)
      .with(from: "USD", to: "EUR", date: Date.current)
      .once
      .returns(OpenStruct.new(rate: 0.5))

    assert sync_wallet!

    assert_equal [ [ 50, "EUR" ], [ 100, "EUR" ], [ 150, "EUR" ] ], synced_balances
  end

  test "keeps balances in USD when no rate is found, without looking it up again per asset" do
    @family.update!(currency: "EUR")
    ExchangeRate.expects(:find_or_fetch_rate).once.returns(nil)

    assert sync_wallet!

    assert_equal [ [ 100, "USD" ], [ 200, "USD" ], [ 300, "USD" ] ], synced_balances
  end

  test "keeps balances in USD when the rate is zero" do
    @family.update!(currency: "EUR")
    ExchangeRate.expects(:find_or_fetch_rate).once.returns(OpenStruct.new(rate: 0))

    assert sync_wallet!

    assert_equal [ [ 100, "USD" ], [ 200, "USD" ], [ 300, "USD" ] ], synced_balances
  end

  test "keeps balances in USD and finishes the sync when the rate lookup raises" do
    @family.update!(currency: "EUR")
    ExchangeRate.expects(:find_or_fetch_rate).once.raises(StandardError, "provider unavailable")

    assert sync_wallet!

    assert_equal [ [ 100, "USD" ], [ 200, "USD" ], [ 300, "USD" ] ], synced_balances
  end

  test "looks up no rate for a USD family" do
    @family.update!(currency: "USD")
    ExchangeRate.expects(:find_or_fetch_rate).never

    assert sync_wallet!

    assert_equal [ [ 100, "USD" ], [ 200, "USD" ], [ 300, "USD" ] ], synced_balances
  end

  private
    def sync_wallet!
      CoinstatsItem::DefiAccountManager.new(@coinstats_item)
        .sync_wallet!(address: "0xABC", blockchain: "ethereum", provider: @provider)
    end

    def synced_balances
      @coinstats_item.coinstats_accounts.reload
        .sort_by { |account| account.raw_payload["coinId"] }
        .map { |account| [ account.raw_payload["balance"].to_d, account.currency ] }
    end

    def defi_response(usd_values)
      assets = usd_values.each_with_index.map do |usd, index|
        { coinId: "coin-#{index}", symbol: "TKN#{index}", title: "Supplied", amount: 1, price: { USD: usd } }
      end
      protocols = [ { id: "aave", name: "Aave", investments: [ { name: "Lending", assets: assets } ] } ]
      Provider::Response.new(success?: true, data: { protocols: protocols }, error: nil)
    end
end
