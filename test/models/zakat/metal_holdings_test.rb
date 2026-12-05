require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

# Gold and silver entered by weight on the zakat page.
class Zakat::MetalHoldingsTest < ActiveSupport::TestCase
  include ZakatTestHelper

  setup do
    @user = zakat_user
    # Gold at 100/g puts the gold nisab at 8,500 (85 g).
    zakat_prices(@user, gold: 100, silver: 1)
  end

  test "validates metal, weight, purity and date" do
    holding = ZakatMetalHolding.new(user: @user, metal: "copper", grams: 0, purity: 1.5, purpose: "investment", acquired_on: Date.current + 1)

    assert_not holding.valid?
    assert_includes holding.errors.attribute_names, :metal
    assert_includes holding.errors.attribute_names, :grams
    assert_includes holding.errors.attribute_names, :purity
    assert_includes holding.errors.attribute_names, :acquired_on
  end

  test "values only the pure metal and labels by karat" do
    holding = add_holding(grams: 200, purity_option: "k21")

    assert_equal BigDecimal("175"), holding.pure_grams
    assert_equal "Gold · 200 g · 21k", holding.label
    assert_equal "investment_gold", holding.treatment
  end

  test "gold bars held all year count in full on their own" do
    add_holding(grams: 200, purity_option: "k24", acquired_on: 400.days.ago.to_date)

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal :due, result.status
    assert_equal BigDecimal("19980"), result.zakatable_wealth
    assert_equal BigDecimal("499.5"), result.zakat_due
    item = result.line_items.find { |line| line.accountable_type == "ZakatMetalHolding" }
    assert_equal "investment_gold", item.treatment
  end

  test "gold is added to cash savings" do
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 5_000 })
    add_holding(grams: 40, purity_option: "k24", acquired_on: 400.days.ago.to_date)

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal :due, result.status
    assert_equal BigDecimal("8996"), result.zakatable_wealth
  end

  test "jewelry follows the madhab's jewelry ruling" do
    add_holding(grams: 200, purity_option: "k21", purpose: "jewelry", acquired_on: 400.days.ago.to_date)

    assert_equal BigDecimal("437.5"), zakat_result(@user, madhab: "hanafi").zakat_due
    maliki = zakat_result(@user, madhab: "maliki")
    assert_equal 0, maliki.headline_amount
    assert_equal BigDecimal("0"), maliki.zakatable_wealth
  end

  test "gold acquired recently starts a new hawl" do
    add_holding(grams: 200, purity_option: "k24", acquired_on: 100.days.ago.to_date)

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal :hawl_in_progress, result.status
    assert_equal 100.days.ago.to_date, result.current_hawl.started_on
  end

  test "silver is valued at the silver price" do
    add_holding(metal: "silver", grams: 1_000, purity_option: "s925", acquired_on: 400.days.ago.to_date)

    result = zakat_result(@user, madhab: "shafii")

    assert_equal BigDecimal("925"), result.zakatable_wealth
    assert_equal :due, result.status
  end

  private
    def add_holding(metal: "gold", grams:, purity_option:, purpose: "investment", acquired_on: nil)
      ZakatMetalHolding.create!(
        user: @user, metal: metal, grams: grams, purity: ZakatMetalHolding::PURITIES.dig(metal, purity_option),
        purpose: purpose, acquired_on: acquired_on
      )
    end
end
