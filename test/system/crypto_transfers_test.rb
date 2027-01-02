require "application_system_test_case"

class CryptoTransfersTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(locale: "en")
    sign_in @user
    @exchange = accounts(:crypto)
    @exchange.crypto.update!(subtype: "exchange")
    @wallet = @exchange.family.accounts.create!(
      name: "Hardware wallet", balance: 0, currency: "USD", owner: @user, accountable: Crypto.new(subtype: "wallet")
    )
    eth = Security.create!(ticker: "ETHUSD", name: "Ethereum", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    create_trade(eth, account: @exchange, qty: 2, price: 2000, date: 10.days.ago.to_date)
  end

  test "transferring crypto from the activity menu" do
    visit account_url(@exchange, tab: "activity")

    within("[data-testid='activity-menu']") { click_button I18n.t("accounts.show.activity.new") }
    click_link I18n.t("accounts.show.activity.new_crypto_transfer")

    within "turbo-frame#modal" do
      click_button I18n.t("crypto_transfers.form.select_account")
      find("[role='option']", text: @wallet.name).click
      fill_in I18n.t("crypto_transfers.form.sent_qty"), with: "1"
      fill_in I18n.t("crypto_transfers.form.received_qty"), with: "0.998"
      page.save_screenshot(Rails.root.join("tmp/screenshots/crypto-transfer.png"))
      click_button I18n.t("crypto_transfers.form.submit")
    end

    assert_text I18n.t("crypto_transfers.create.success")
    assert_text "Sent 1 ETH"
    page.save_screenshot(Rails.root.join("tmp/screenshots/crypto-transfer-done.png"))
    assert_equal BigDecimal("0.998"), @wallet.trades.sole.qty
  end
end
