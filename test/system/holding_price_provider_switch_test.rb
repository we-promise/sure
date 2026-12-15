require "application_system_test_case"
require "ostruct"

# Set SCREENSHOT_DIR to save a screenshot of each step.
class HoldingPriceProviderSwitchTest < ApplicationSystemTestCase
  include EntriesTestHelper

  # Quotes a flat price in SEK for every day asked.
  class FakeProvider
    def initialize(price)
      @price = price
    end

    def fetch_security_prices(symbol:, exchange_operating_mic:, start_date:, end_date:)
      rows = (start_date..end_date).map { |date| OpenStruct.new(symbol: symbol, date: date, price: @price, currency: "SEK") }
      Provider::Response.new(success?: true, data: rows, error: nil)
    end
  end

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)

    stub_securities_providers("yahoo_finance", "eodhd")
    Security.stubs(:provider_for).returns(nil)
    Security.stubs(:provider_for).with("yahoo_finance").returns(FakeProvider.new(560))
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new(570.63))

    @account = @user.family.accounts.create!(name: "Avanza ISK", balance: 5706.3, cash_balance: 0, currency: "SEK", accountable: Investment.new)
    @security = Security.create!(ticker: "0P00005U1J", exchange_operating_mic: "XSTO", name: "Avanza Zero",
                                 country_code: "SE", price_provider: "yahoo_finance")
    (20.days.ago.to_date..Date.current).each { |date| @security.prices.create!(date: date, price: 560, currency: "SEK") }
    create_trade(@security, account: @account, qty: 10, price: 500, currency: "SEK", date: 20.days.ago.to_date)
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    @holding = @account.holdings.find_by!(security: @security, date: Date.current)

    eodhd_listing = Security.new(ticker: "0P00005U1J", exchange_operating_mic: "EUFUND", name: "Avanza Zero",
                                 country_code: "SE", price_provider: "eodhd")
    eodhd_listing.search_currency = "SEK"
    eodhd_listing.search_isin = "SE0001718388"
    Security.stubs(:search_provider).returns([ eodhd_listing ])
  end

  test "moving a holding's security onto another price provider" do
    visit account_path(@account, tab: "holdings")
    find("a[href='#{holding_path(@holding)}']", match: :first).click

    within "dialog" do
      assert_text I18n.t("holdings.show.price_provider_description", provider: "Yahoo Finance")
      screenshot("1-holding-drawer")
      click_on I18n.t("holdings.show.change_price_provider")
    end

    within "#modal dialog" do
      assert_text I18n.t("holdings.price_providers.edit.title")
      assert_select "provider", selected: "EODHD"
      screenshot("2-change-provider-modal")

      find("input[role='combobox']").set("avanza zero")
      assert_selector ".hw-combobox [role='option']", text: "Avanza Zero"
      screenshot("3-pick-listing")
      find(".hw-combobox [role='option']", text: "Avanza Zero").click

      click_on I18n.t("holdings.price_providers.edit.submit", provider: "EODHD")
    end

    assert_text I18n.t("holdings.price_providers.update.success", name: "Avanza Zero", provider: "EODHD")
    screenshot("4-switched")

    eodhd_listing = Security.find_by!(ticker: "0P00005U1J", exchange_operating_mic: "EUFUND")
    assert_equal "eodhd", eodhd_listing.price_provider
    assert_equal eodhd_listing, @account.holdings.find_by!(date: Date.current).security
    assert_equal "yahoo_finance", @security.reload.price_provider

    find("a[href='#{holding_path(@account.holdings.find_by!(date: Date.current))}']", match: :first).click
    within "dialog" do
      assert_text I18n.t("holdings.show.price_provider_description", provider: "EODHD")
      screenshot("5-holding-drawer-after")
    end
  end

  private
    def screenshot(name)
      return if ENV["SCREENSHOT_DIR"].blank?

      sleep 0.4 # let dialogs finish opening
      page.save_screenshot(File.join(ENV["SCREENSHOT_DIR"], "#{name}.png"))
    end
end
