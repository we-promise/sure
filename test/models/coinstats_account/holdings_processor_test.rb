require "test_helper"

class CoinstatsAccount::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    item = CoinstatsItem.create!(family: families(:dylan_family), name: "CoinStats", api_key: "test_api_key_123")
    @account = item.family.accounts.create!(accountable: Crypto.new, name: "Ethereum", balance: 0, currency: "USD")
    @coinstats_account = item.coinstats_accounts.create!(
      name: "Ethereum", currency: "USD", account_id: "ethereum",
      raw_payload: { address: "0x123abc", blockchain: "ethereum", symbol: "ETH", amount: 1.5, price: 2000 }
    )
    AccountProvider.create!(account: @account, provider: @coinstats_account)
    Security.create!(ticker: "CRYPTO:ETH", offline: true)
  end

  test "reports a coin the wallet no longer holds as an empty position once" do
    process
    @coinstats_account.update!(raw_payload: @coinstats_account.raw_payload.except("symbol", "amount", "price"))

    travel 1.day do
      process
      assert_equal [ [ Date.yesterday, BigDecimal("1.5") ], [ Date.current, 0 ] ], @account.holdings.order(:date).pluck(:date, :qty)
    end

    travel 2.days do
      assert_no_difference("Holding.count") { process }
    end
  end

  test "keeps reporting a coin under the security of its own it was given" do
    process
    own_security = Security.create!(ticker: "CRYPTO:ETH:ETHEREUM", offline: true)
    @account.holdings.update_all(security_id: own_security.id, provider_security_id: own_security.id)

    travel 1.day do
      calculate_holding(own_security)
      process
      assert_equal [ [ own_security.id, BigDecimal("2000"), @coinstats_account.account_provider.id ] ],
        @account.holdings.where(date: Date.current).pluck(:security_id, :price, :account_provider_id)
    end

    @coinstats_account.update!(raw_payload: @coinstats_account.raw_payload.except("symbol", "amount", "price"))
    travel 2.days do
      calculate_holding(own_security)
      process
      assert_equal [ [ own_security.id, 0 ] ], @account.holdings.where(date: Date.current).pluck(:security_id, :qty)
    end
  end

  test "reports nothing for a coin the wallet never held" do
    @coinstats_account.update!(raw_payload: { address: "0x123abc", blockchain: "ethereum", symbol: "ETH", amount: 0 })

    assert_no_difference("Holding.count") { process }
  end

  private
    # What an account sync leaves when it runs before the day's import.
    def calculate_holding(security)
      @account.holdings.create!(security: security, date: Date.current, qty: 1.5, price: 1900, amount: 2850, currency: "USD")
    end

    def process
      CoinstatsAccount::HoldingsProcessor.new(@coinstats_account.reload).process
    end
end
