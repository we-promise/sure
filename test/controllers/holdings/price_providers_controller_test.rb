require "test_helper"

class Holdings::PriceProvidersControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @holding = holdings(:one)
    @holding.security.update!(price_provider: "yahoo_finance")
    stub_securities_providers("yahoo_finance", "eodhd")
    Security.stubs(:provider_for).returns(Object.new)
  end

  test "edit offers the enabled providers other than the current one" do
    get edit_holding_price_provider_path(@holding)

    assert_response :success
    assert_select "select[name=provider] option", count: 1
    assert_select "select[name=provider] option[value=eodhd]"
    assert_select "turbo-frame#price_provider_listing input[name=provider][value=eodhd]"
    assert_select "input[name=source_security_id][value='#{@holding.security_id}']", count: 2
  end

  test "edit offers the default provider for a security no provider tracks" do
    default = Object.new
    Security.stubs(:providers).returns([ default ])
    Security.stubs(:provider_key_for).with(default).returns("yahoo_finance")
    @holding.security.update!(price_provider: nil, offline: true, offline_reason: nil)

    get edit_holding_price_provider_path(@holding)

    assert_select "select[name=provider] option[value=yahoo_finance]"
  end

  test "picking another provider keeps the security the dialog was opened for" do
    opened_for = @holding.security_id
    @holding.update!(security: securities(:msft))

    get edit_holding_price_provider_path(@holding), params: { provider: "eodhd", source_security_id: opened_for }

    assert_select "turbo-frame#price_provider_listing input[name=source_security_id][value='#{opened_for}']"
  end

  test "update refuses a holding that moved to another listing while the dialog was open" do
    Security::ProviderSwitch.any_instance.expects(:save).never
    opened_for = @holding.security_id
    @holding.update!(security: securities(:msft))

    patch holding_price_provider_path(@holding), params: { provider: "eodhd", security_id: "AAPL|XNAS|eodhd", source_security_id: opened_for }

    assert_response :unprocessable_entity
    assert_includes response.body, ERB::Util.html_escape(I18n.t("holdings.price_providers.update.errors.holding_changed"))
  end

  test "update switches the security and returns to the holdings tab" do
    Security::ProviderSwitch.any_instance.expects(:save).returns(true)

    patch holding_price_provider_path(@holding), params: { provider: "eodhd", security_id: "AAPL|XNAS|eodhd", source_security_id: @holding.security_id }

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.price_providers.update.success", name: @holding.name, provider: "EODHD"), flash[:notice]
  end

  test "update refuses a listing from another provider's results" do
    Security::ProviderSwitch.any_instance.expects(:save).never

    patch holding_price_provider_path(@holding), params: { provider: "eodhd", security_id: "AAPL|XNAS|yahoo_finance", source_security_id: @holding.security_id }

    assert_response :unprocessable_entity
    assert_includes response.body, ERB::Util.html_escape(I18n.t("holdings.price_providers.update.listing_required", provider: "EODHD"))
  end

  test "update shows why a switch was refused" do
    Security::ProviderSwitch.any_instance.stubs(:save).returns(false)
    Security::ProviderSwitch.any_instance.stubs(:error).returns(:no_prices)

    patch holding_price_provider_path(@holding), params: { provider: "eodhd", security_id: "AAPL|XNAS|eodhd", source_security_id: @holding.security_id }

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("holdings.price_providers.update.errors.no_prices", provider: "EODHD")
  end

  test "a read-only share cannot switch the provider" do
    sign_in users(:family_member)
    account = @holding.account
    account.account_shares.where(user: users(:family_member)).delete_all
    account.account_shares.create!(user: users(:family_member), permission: "read_only")

    patch holding_price_provider_path(@holding), params: { provider: "eodhd", security_id: "AAPL|XNAS|eodhd", source_security_id: @holding.security_id }

    assert_equal "yahoo_finance", @holding.security.reload.price_provider
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "a cash position cannot be switched by requesting the actions directly" do
    cash = Security.cash_for(@holding.account)
    holding = @holding.account.holdings.create!(security: cash, date: Date.current, qty: 100, price: 1, amount: 100, currency: "USD")

    get edit_holding_price_provider_path(holding)
    assert_redirected_to account_path(holding.account, tab: "holdings")

    assert_no_difference -> { Security.count } do
      patch holding_price_provider_path(holding), params: { provider: "eodhd", security_id: "NEWCO|XNAS|eodhd" }
    end
    assert_redirected_to account_path(holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.price_providers.update.errors.cash"), flash[:alert]
    assert_equal cash, holding.reload.security
  end

  test "the holding drawer links to the switch" do
    get holding_path(@holding)

    assert_select "a[href='#{edit_holding_price_provider_path(@holding)}']"
  end
end
