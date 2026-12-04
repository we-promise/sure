require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

class Zakat::CalculatorTest < ActiveSupport::TestCase
  include ZakatTestHelper

  setup do
    @user = zakat_user
    # Gold at 100/g puts the gold nisab at 8,500 (85 g) or 8,748 (87.48 g);
    # silver at 1/g puts the silver nisab near 600.
    zakat_prices(@user, gold: 100, silver: 1)
  end

  test "a full year above the nisab makes 2.5% due on the anniversary" do
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 20_000 })

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal :due, result.status
    assert_equal BigDecimal("500"), result.zakat_due
    assert_equal BigDecimal("500"), result.outstanding
    assert_equal BigDecimal("8500"), result.nisab.value
    assert_equal "gold", result.nisab.metal
    assert_equal result.last_completed_hawl.due_on, result.assessment_date
  end

  test "payments in the hawl reduce what is outstanding" do
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 20_000 })
    ZakatPayment.where(user: @user).create!(paid_on: 10.days.ago.to_date, amount: 200, currency: "USD", recipient_category: "poor")

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal BigDecimal("200"), result.paid_toward_due
    assert_equal BigDecimal("300"), result.outstanding
  end

  test "a hawl still running projects zakat at its end" do
    zakat_cash_account(@user, balances: { 100.days.ago.to_date => 20_000 })

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal :hawl_in_progress, result.status
    assert_equal BigDecimal("500"), result.projected_zakat
    assert_equal 100.days.ago.to_date, result.current_hawl.started_on
    assert_operator result.days_until_due, :>, 0
  end

  test "wealth under the nisab owes nothing" do
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 1_000 })

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal :below_nisab, result.status
    assert_equal 0, result.headline_amount
  end

  test "the silver nisab brings smaller savings into zakat" do
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 1_000 })

    result = zakat_result(@user, madhab: "shafii")

    assert_equal :due, result.status
    assert_equal "silver", result.nisab.metal
    assert_equal BigDecimal("25"), result.zakat_due
  end

  test "a dip below the nisab restarts the majority's hawl but not the Hanafi's" do
    zakat_cash_account(@user, balances: {
      400.days.ago.to_date => 20_000,
      200.days.ago.to_date => 100,
      199.days.ago.to_date => 20_000
    })

    assert_equal :due, zakat_result(@user, madhab: "hanafi").status
    assert_equal :hawl_in_progress, zakat_result(@user, madhab: "shafii").status
  end

  test "debts are deducted according to the madhab" do
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 20_000 })
    card = @user.family.accounts.create!(name: "Card", accountable: CreditCard.new, balance: 4_000, currency: "USD", owner: @user)
    card.balances.create!(date: 400.days.ago.to_date, balance: 4_000, cash_balance: 4_000, start_cash_balance: 4_000, currency: "USD", flows_factor: -1)

    assert_equal BigDecimal("16000"), zakat_result(@user, madhab: "hanbali").zakatable_wealth
    assert_equal BigDecimal("20000"), zakat_result(@user, madhab: "shafii").zakatable_wealth
  end

  test "every counted line names the rule it followed" do
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 20_000 })

    result = zakat_result(@user, madhab: "maliki")

    assert result.line_items.any?
    result.line_items.each do |item|
      assert item.rule.id.present?
      assert Zakat::Rulebook.instance.rule(item.rule.id)
    end
  end

  test "an earlier unpaid year is carried as a debt into the next" do
    zakat_cash_account(@user, balances: { 800.days.ago.to_date => 20_000 })

    result = zakat_result(@user, madhab: "contemporary")

    assert result.missed_years.any?
    first = result.missed_years.first
    assert_equal BigDecimal("500"), first[:zakat]
    assert_equal BigDecimal("500"), first[:outstanding]
    assert_includes result.warnings, { code: "unpaid_past_years", count: 1 }
  end

  test "payments settle the oldest unpaid year first and are never counted twice" do
    zakat_cash_account(@user, balances: { 800.days.ago.to_date => 20_000 })
    ZakatPayment.where(user: @user).create!(paid_on: 5.days.ago.to_date, amount: 600, currency: "USD")

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal BigDecimal("0"), result.missed_years.first[:outstanding]
    assert_equal BigDecimal("100"), result.paid_toward_due
    # The unpaid 500 on the second due date was a debt against that year.
    assert_equal BigDecimal("487.5"), result.zakat_due
    assert_not_includes result.warnings.map { |w| w[:code] }, "unpaid_past_years"
  end

  test "no metal price means no guess at the nisab" do
    ZakatMetalPrice.where(family: @user.family).delete_all
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 20_000 })

    result = zakat_result(@user, madhab: "contemporary")

    assert_equal :no_prices, result.status
    assert_includes result.warnings.map { |w| w[:code] }, "no_metal_price"
  end

  test "an account shared with the user is not counted twice" do
    owner = @user.family.users.create!(email: "owner-#{SecureRandom.hex(3)}@example.com", password: "password123", password_confirmation: "password123")
    account = zakat_cash_account(owner, balances: { 400.days.ago.to_date => 20_000 }, name: "Joint")
    account.share_with!(@user)

    result = zakat_result(@user, madhab: "contemporary")
    line = result.line_items.find { |item| item.account_id == account.id }

    assert_equal 0, line.ownership
    assert_includes line.warnings, "shared_account"
  end
end
