require "test_helper"

# Every provider that offers a balance adjustment, taken through its real
# processor: an adjustment is applied on top of the reported balance once per
# sync, never on top of itself, and stops when the provider catches up.
class Account::ProviderBalanceAdjustmentTest < ActiveSupport::TestCase
  REPORTED = 1000
  ADJUSTMENT = -25
  ADJUSTED = REPORTED + ADJUSTMENT

  PROVIDER_ACCOUNTS = {
    "CoinstatsAccount" => [ Crypto, ->(test) {
      test.family.coinstats_items.create!(name: "CoinStats", api_key: "key").coinstats_accounts
        .create!(name: "Wallet", currency: "USD", current_balance: REPORTED)
    } ],
    "EnableBankingAccount" => [ Depository, ->(test) {
      test.family.enable_banking_items.create!(name: "Bank", country_code: "FR", application_id: "app", client_certificate: "cert")
        .enable_banking_accounts.create!(name: "Checking", uid: "eb_adjusted", currency: "USD", current_balance: REPORTED)
    } ],
    "IbkrAccount" => [ Investment, ->(test) {
      test.family.ibkr_items.create!(name: "IBKR", query_id: "QUERY", token: "TOKEN").ibkr_accounts
        .create!(name: "Main", ibkr_account_id: "U100", currency: "USD", current_balance: REPORTED, cash_balance: 100, report_date: Date.current)
    } ],
    "IndexaCapitalAccount" => [ Investment, ->(test) { test.provider_fixture(:indexa_capital_accounts, :mutual_fund) } ],
    "PlaidAccount" => [ Depository, ->(test) {
      test.plaid_items(:one).plaid_accounts.create!(
        plaid_id: "plaid_adjusted", name: "Checking", plaid_type: "depository", plaid_subtype: "checking",
        currency: "USD", current_balance: REPORTED, available_balance: REPORTED
      )
    } ],
    "QuestradeAccount" => [ Investment, ->(test) {
      test.family.questrade_items.create!(name: "Questrade", refresh_token: "token").questrade_accounts
        .create!(questrade_account_id: "100", name: "Margin", currency: "USD", current_balance: REPORTED, cash_balance: 100)
    } ],
    "RedbarkAccount" => [ Depository, ->(test) { test.provider_fixture(:redbark_accounts, :savings_account) } ],
    "SimplefinAccount" => [ Depository, ->(test) {
      test.family.simplefin_items.create!(name: "SimpleFIN", access_url: "https://example.com/token").simplefin_accounts
        .create!(name: "Checking", account_id: "sf_adjusted", currency: "USD", account_type: "checking", current_balance: REPORTED)
    } ],
    "SnaptradeAccount" => [ Investment, ->(test) { test.provider_fixture(:snaptrade_accounts, :fidelity_401k) } ],
    "TradeRepublicAccount" => [ Depository, ->(test) { test.provider_fixture(:trade_republic_accounts, :cash_account) } ],
    "Trading212Account" => [ Investment, ->(test) { test.provider_fixture(:trading212_accounts, :main_account) } ]
  }.freeze

  test "every provider that offers an adjustment is covered here" do
    assert_equal Account::PROVIDER_BALANCE_ADJUSTMENT_PROVIDER_TYPES.sort, PROVIDER_ACCOUNTS.keys.sort
    assert_empty PROVIDER_ACCOUNTS.keys - Provider::Factory.registered_provider_types
  end

  PROVIDER_ACCOUNTS.each_key do |provider_type|
    test "#{provider_type} applies an adjustment once however often it syncs" do
      account, provider_account = link(provider_type)
      sync(provider_account)
      assert_balances account, REPORTED

      adjust(account)
      assert_balances account, ADJUSTED

      2.times do
        sync(provider_account)

        assert_balances account, ADJUSTED
        assert_equal ADJUSTMENT, account.provider_balance_adjustment
        assert_equal REPORTED, provider_account.reload.current_balance
      end
    end

    test "#{provider_type} drops an adjustment once the reported balance includes it" do
      account, provider_account = link(provider_type)
      sync(provider_account)
      adjust(account)

      report(provider_account, ADJUSTED)
      2.times do
        sync(provider_account)

        assert_balances account, ADJUSTED
        assert_equal 0, account.provider_balance_adjustment
        assert_equal ADJUSTMENT, account.provider_balance_adjustment_caught_up_amount
      end
    end
  end

  test "a provider that writes its own balance does not offer an adjustment" do
    account = family.accounts.create!(name: "Unsupported", balance: 0, currency: "USD", accountable: Depository.new)
    link = account.account_providers.create!(provider: mercury_accounts(:checking_account))
    excluded = Provider::Factory.registered_provider_types - Account::PROVIDER_BALANCE_ADJUSTMENT_PROVIDER_TYPES
    assert_includes excluded, link.provider_type

    excluded.each do |provider_type|
      link.update_columns(provider_type: provider_type)

      assert_not account.reload.supports_provider_balance_adjustment?, provider_type
    end
  end

  def family = families(:dylan_family)

  def provider_fixture(set, name)
    public_send(set, name).tap { |provider_account| report(provider_account, REPORTED, currency: "USD") }
  end

  private
    def link(provider_type)
      accountable, build = PROVIDER_ACCOUNTS.fetch(provider_type)
      provider_account = build.call(self)
      account = family.accounts.create!(name: "Adjusted", balance: 0, currency: "USD", accountable: accountable.new)
      AccountProvider.create!(account: account, provider: provider_account)
      [ account, provider_account ]
    end

    # Trade Republic reports a cash account's balance as its cash as well.
    def report(provider_account, balance, **attributes)
      attributes[:cash_balance] = balance if provider_account.is_a?(TradeRepublicAccount)
      provider_account.update!(current_balance: balance, **attributes)
    end

    # Loaded again each time, as each sync does.
    def sync(provider_account)
      provider_account = provider_account.class.find(provider_account.id)
      "#{provider_account.class.name}::Processor".constantize.new(provider_account).process
    end

    def adjust(account)
      result = account.reload.set_provider_balance_adjustment(amount: ADJUSTMENT, reason: "Institution balance correction")
      assert result.success?, result.error
    end

    def assert_balances(account, expected)
      account.reload
      assert_equal expected, account.balance
      assert_equal expected, account.current_anchor_balance
      assert_equal expected, account.cash_balance if account.balance_type == :cash
    end
end
