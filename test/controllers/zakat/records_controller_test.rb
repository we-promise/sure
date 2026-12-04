require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

# Payments, harvests, herds, metal prices and per-account treatment: the
# records the ledger cannot know, each scoped to the signed-in user.
class Zakat::RecordsControllerTest < ActionDispatch::IntegrationTest
  include ZakatTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    @account = zakat_cash_account(@user, balances: { 30.days.ago.to_date => 5_000 }, name: "Zakat savings")
    sign_in @user
  end

  test "records and removes a zakat payment" do
    assert_difference -> { ZakatPayment.where(user: @user).count }, 1 do
      post zakat_payments_url, params: { zakat_payment: { paid_on: Date.current, amount: "125.50", recipient_category: "needy" } }
    end
    payment = ZakatPayment.where(user: @user).last
    assert_equal @user.family.primary_currency_code, payment.currency
    assert_equal "needy", payment.recipient_category

    assert_difference -> { ZakatPayment.where(user: @user).count }, -1 do
      delete zakat_payment_url(payment)
    end
  end

  test "cannot remove another user's payment" do
    other = users(:family_member)
    payment = ZakatPayment.where(user: other).create!(paid_on: Date.current, amount: 10, currency: "USD")

    delete zakat_payment_url(payment)

    assert_response :not_found
    assert ZakatPayment.exists?(payment.id)
  end

  test "adds a harvest and a herd" do
    post zakat_harvests_url, params: { zakat_harvest: { crop: "olives", harvested_on: Date.current, quantity_kg: 1500, irrigation: "rain", output_kg: 300, ownership_percent: 100 } }
    post zakat_herds_url, params: { zakat_livestock_herd: { species: "sheep_goat", head_count: 45, purpose: "grazing", held_since: 2.years.ago.to_date, ownership_percent: 100 } }

    assert_equal 1, ZakatHarvest.where(user: @user).count
    assert_equal 1, ZakatLivestockHerd.where(user: @user).count
  end

  test "stores a manual price per gram of pure metal" do
    post zakat_metal_prices_url, params: { zakat_metal_price: { metal: "gold", date: Date.current, price: "3110.34768", unit: "ounce", karat: "24" } }

    price = ZakatMetalPrice.find_by!(family: @user.family, metal: "gold", date: Date.current)
    assert_in_delta 100.0, price.price_per_gram.to_f, 0.001
    assert_equal ZakatMetalPrice::MANUAL_SOURCE, price.source
  end

  test "sets and resets an account's treatment" do
    patch zakat_account_setting_url(@account.id), params: { zakat_account_setting: { treatment: "retirement", zakatable_percent: "40" } }

    setting = ZakatAccountSetting.where(user: @user).find_by!(account: @account)
    assert_equal "retirement", setting.treatment

    patch zakat_account_setting_url(@account.id), params: { zakat_account_setting: { treatment: "", zakatable_percent: "" } }

    assert_not ZakatAccountSetting.where(user: @user).exists?(account: @account)
  end
end
