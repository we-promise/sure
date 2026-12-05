require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

# Adding and removing gold and silver on the zakat page.
class Zakat::MetalHoldingsControllerTest < ActionDispatch::IntegrationTest
  include ZakatTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    zakat_cash_account(@user, balances: { 30.days.ago.to_date => 5_000 }, name: "Zakat savings")
    ZakatProfile.create!(user: @user, madhab: "contemporary", onboarded_at: Time.current)
    sign_in @user
  end

  test "the zakat page offers to add gold or silver" do
    get zakat_url

    assert_response :success
    assert_select "#zakat-metal-holdings"
    assert_select "select[name='zakat_metal_holding[purity_option]']"
  end

  test "adds gold by karat and removes it" do
    assert_difference -> { ZakatMetalHolding.where(user: @user).count }, 1 do
      post zakat_metal_holdings_url, params: { zakat_metal_holding: { metal: "gold", grams: "50", purity_option: "k21", purpose: "jewelry", acquired_on: "", name: "" } }
    end
    holding = ZakatMetalHolding.where(user: @user).last
    assert_equal BigDecimal("0.875"), holding.purity
    assert_equal "jewelry", holding.purpose
    assert_nil holding.acquired_on

    get zakat_url
    assert_select "#zakat-metal-holdings", text: /Gold · 50 g · 21k/

    assert_difference -> { ZakatMetalHolding.where(user: @user).count }, -1 do
      delete zakat_metal_holding_url(holding)
    end
  end

  test "rejects a purity that does not match the metal" do
    assert_no_difference -> { ZakatMetalHolding.count } do
      post zakat_metal_holdings_url, params: { zakat_metal_holding: { metal: "silver", grams: "50", purity_option: "k21", purpose: "investment" } }
    end
    assert_redirected_to zakat_url
  end

  test "cannot remove another user's gold" do
    holding = ZakatMetalHolding.create!(user: users(:family_member), metal: "gold", grams: 10, purity: 1, purpose: "investment")

    delete zakat_metal_holding_url(holding)

    assert_response :not_found
    assert ZakatMetalHolding.exists?(holding.id)
  end
end
