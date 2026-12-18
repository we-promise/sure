# frozen_string_literal: true

require "test_helper"

class CoinbaseAccount::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = CoinbaseItem.create!(family: @family, name: "Coinbase", api_key: "k", api_secret: "s")
    @coinbase_account = @item.coinbase_accounts.create!(
      name: "ETH Wallet",
      account_id: "cb_eth_123",
      currency: "ETH",
      current_balance: 0,
      raw_payload: { "native_balance" => { "amount" => "0", "currency" => "USD" } }
    )
    @account = Account.create!(
      family: @family,
      name: "Coinbase ETH",
      balance: 0,
      currency: "USD",
      accountable: Crypto.create!(subtype: "exchange")
    )
    @account_provider = AccountProvider.create!(account: @account, provider: @coinbase_account)
    @security = Security.create!(ticker: "CRYPTO:ETH", name: "ETH", exchange_operating_mic: "XCBS", offline: true)
    @coinbase_account.reload
    CoinbaseAccount::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(@security)
  end

  test "an emptied wallet moves the provider snapshot to today at zero" do
    provider_holding(date: Date.current - 1.day, qty: 15)

    CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process

    assert_equal Date.current, @account.latest_provider_holdings_snapshot_date
    today = @account.holdings.find_by!(date: Date.current, account_provider_id: @account_provider.id)
    assert_equal 0, today.qty
    assert_equal 0, today.amount
    assert_equal 0, today.price
  end

  test "an earlier row from today is zeroed when the wallet empties" do
    provider_holding(date: Date.current, qty: 15)

    assert_no_difference -> { @account.holdings.count } do
      CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process
    end

    assert_equal 0, @account.holdings.find_by!(date: Date.current).qty
  end

  test "a wallet already empty on the last snapshot adds no zero row" do
    provider_holding(date: Date.current - 2.days, qty: 15)
    provider_holding(date: Date.current - 1.day, qty: 0)

    assert_no_difference -> { @account.holdings.count } do
      CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process
    end

    assert_equal Date.current - 1.day, @account.latest_provider_holdings_snapshot_date
  end

  test "an emptied wallet still gets a zero row when another provider has a newer holding" do
    other_provider = AccountProvider.create!(account: @account, provider: mercury_accounts(:checking_account))
    provider_holding(date: Date.current - 2.days, qty: 15)
    provider_holding(date: Date.current - 1.day, qty: 3, account_provider: other_provider, external_id: "other_newer")

    CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process

    today = @account.holdings.find_by!(date: Date.current, account_provider_id: @account_provider.id)
    assert_equal 0, today.qty
  end

  test "clearing an emptied wallet keeps another provider's active position current" do
    other_provider = AccountProvider.create!(account: @account, provider: mercury_accounts(:checking_account))
    btc = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XCBS", offline: true)
    provider_holding(date: Date.current - 2.days, qty: 15)
    provider_holding(date: Date.current - 1.day, qty: 2, account_provider: other_provider, external_id: "other_btc", security: btc)

    CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process

    assert_equal 0, @account.holdings.find_by!(date: Date.current, account_provider_id: @account_provider.id).qty
    assert_equal [ [ btc.id, 2 ] ], @account.current_holdings.pluck(:security_id, :qty)
    assert_equal({ @security.id => 0, btc.id => 2 }, Holding::PortfolioSnapshot.new(@account).to_h)
  end

  test "another provider's same-day row for the security is not reported as saved or shadowed by the stale wallet" do
    other_provider = AccountProvider.create!(account: @account, provider: mercury_accounts(:checking_account))
    provider_holding(date: Date.current - 2.days, qty: 15)
    provider_holding(date: Date.current, qty: 3, account_provider: other_provider, external_id: "other_eth_today")

    assert_nil CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process

    assert_equal [ [ @security.id, 3 ] ], @account.current_holdings.pluck(:security_id, :qty)
    assert_equal({ @security.id => 3 }, Holding::PortfolioSnapshot.new(@account).to_h)
  end

  test "an unknown balance leaves an earlier row from today untouched" do
    provider_holding(date: Date.current, qty: 15)
    @coinbase_account.update!(current_balance: nil)

    assert_nil CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process

    assert_equal 15, @account.holdings.find_by!(date: Date.current).qty
  end

  test "a payload without a balance amount imports nothing even when native_balance is zero" do
    provider_holding(date: Date.current - 1.day, qty: 15)
    @coinbase_account.update!(
      current_balance: 15,
      raw_payload: { "id" => "cb_eth_123", "balance" => { "currency" => "ETH" }, "native_balance" => { "amount" => "0", "currency" => "USD" } }
    )

    assert_no_difference -> { @account.holdings.count } do
      assert_nil CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process
    end
  end

  test "an explicit zero balance amount still writes the zero snapshot" do
    provider_holding(date: Date.current - 1.day, qty: 15)
    @coinbase_account.update!(
      current_balance: 0,
      raw_payload: { "id" => "cb_eth_123", "balance" => { "amount" => "0", "currency" => "ETH" }, "native_balance" => { "amount" => "0", "currency" => "USD" } }
    )

    CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process

    assert_equal 0, @account.holdings.find_by!(date: Date.current, account_provider_id: @account_provider.id).qty
  end

  test "a wallet that never held anything adds no holding" do
    assert_no_difference -> { @account.holdings.count } do
      CoinbaseAccount::HoldingsProcessor.new(@coinbase_account).process
    end
  end

  private

    def provider_holding(date:, qty:, account_provider: @account_provider, external_id: "coinbase_#{@coinbase_account.account_id}_#{date}", security: @security)
      price = qty.zero? ? 0 : 1_200
      @account.holdings.create!(
        security: security,
        date: date,
        qty: qty,
        price: price,
        amount: qty * price,
        currency: "USD",
        account_provider: account_provider,
        external_id: external_id
      )
    end
end
