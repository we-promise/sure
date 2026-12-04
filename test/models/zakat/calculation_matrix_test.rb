require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

# The QA calculation matrix. Every expected figure is worked out by hand in the
# comment beside it (BigDecimal, 2.5% on a lunar hawl), never read back from
# the engine. Dates are fixed: balances start on HISTORY_FROM, more than one
# lunar year (354/355 days) before AS_OF, so exactly one hawl has completed.
class Zakat::CalculationMatrixTest < ActiveSupport::TestCase
  include ZakatTestHelper

  AS_OF = Date.new(2026, 11, 30)
  HISTORY_FROM = Date.new(2025, 6, 1)
  PRICES_FROM = Date.new(2023, 1, 1)

  setup do
    @user = zakat_user
    # Gold 100/g and silver 1/g (synthetic). With gold_grams overridden to 50
    # the gold nisab is 50 x 100 = 5,000.
    zakat_prices(@user, gold: 100, silver: 1, on: PRICES_FROM)
  end

  # --- Cash, nisab boundaries and the hawl ----------------------------------

  test "basic cash: 10,000 over a 5,000 nisab for a full hawl owes 250" do
    cash(10_000)

    result = calculate

    assert_equal :due, result.status
    assert_equal BigDecimal("5000"), result.nisab.value
    assert_equal BigDecimal("10000"), result.zakatable_wealth
    assert_equal BigDecimal("250"), result.zakat_due              # 10,000 x 0.025
    assert_equal BigDecimal("0.025"), result.rate
  end

  test "one cent below the nisab owes nothing" do
    cash(BigDecimal("4999.99"))

    result = calculate

    assert_equal :below_nisab, result.status
    assert_equal 0, result.zakat_due
    assert_equal 0, result.headline_amount
  end

  test "exactly at the nisab owes 125" do
    cash(5_000)

    result = calculate

    assert_equal :due, result.status
    assert_equal BigDecimal("125"), result.zakat_due              # 5,000 x 0.025
  end

  test "just above the nisab owes 2.5% of it, rounded to the cent" do
    cash(BigDecimal("5000.01"))

    assert_equal BigDecimal("125.00"), calculate.zakat_due.round(2) # 125.00025
  end

  test "an unfinished hawl shows an estimate and time left, nothing due yet" do
    cash(10_000, from: AS_OF - 100)

    result = calculate

    assert_equal :hawl_in_progress, result.status
    assert_equal 0, result.zakat_due
    assert_equal BigDecimal("250"), result.projected_zakat
    assert_operator result.days_until_due, :>, 0
    assert_equal AS_OF - 100, result.current_hawl.started_on
  end

  test "a lunar hawl ends on the Hijri anniversary, 354 or 355 days later" do
    cash(10_000)

    hawl = calculate.last_completed_hawl

    assert_includes [ 354, 355 ], (hawl.due_on - hawl.started_on).to_i
  end

  test "losing all wealth ends the hawl, and nothing is due for it" do
    cash_with_history(HISTORY_FROM => 10_000, Date.new(2025, 12, 1) => 0)

    result = calculate

    assert_not_equal :due, result.status
    assert_equal 0, result.zakat_due
  end

  # --- Gold, silver and units ----------------------------------------------

  test "gold and silver nisab values from grams and price" do
    cash(10_000)

    gold = calculate(profile: Zakat::Profile.new(madhab: "contemporary"))
    silver = calculate(profile: Zakat::Profile.new(madhab: "shafii"))

    assert_equal BigDecimal("8500"), gold.nisab.value            # 85 g x 100
    assert_equal "gold", gold.nisab.metal
    assert_equal BigDecimal("595"), silver.nisab.value           # 595 g x 1
    assert_equal "silver", silver.nisab.metal
  end

  test "Hanafi takes the lower of its own gold and silver weights" do
    cash(10_000)

    nisab = calculate(profile: Zakat::Profile.new(madhab: "hanafi")).nisab

    assert_equal "silver", nisab.metal
    assert_equal BigDecimal("612.36"), nisab.value              # 612.36 g x 1 < 87.48 g x 100
  end

  test "a troy ounce price converts to the same per-gram price" do
    per_gram = BigDecimal("3110.34768") / Zakat::Profile::TROY_OUNCE_GRAMS

    assert_equal BigDecimal("100"), per_gram                    # 3,110.34768 / 31.1034768
  end

  # --- Currency conversion -------------------------------------------------

  test "2,000 EUR at 1.10 plus 8,000 USD is 10,200 and owes 255" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: PRICES_FROM, rate: BigDecimal("1.10"))
    cash(8_000, name: "Dollars")
    cash(2_000, name: "Euros", currency: "EUR")

    result = calculate

    assert_equal BigDecimal("10200"), result.zakatable_wealth   # 2,000 x 1.10 + 8,000
    assert_equal BigDecimal("255"), result.zakat_due            # 10,200 x 0.025
  end

  test "a missing exchange rate leaves the account out with a warning, never as zero silently" do
    cash(8_000, name: "Dollars")
    euros = cash(2_000, name: "Euros", currency: "EUR")

    result = calculate
    line = result.line_items.find { |item| item.account_id == euros.id }

    assert_equal BigDecimal("8000"), result.zakatable_wealth
    assert_includes line.warnings, "missing_rate"
  end

  test "regression: a rate dated after the assessment date is never used" do
    # The only EUR rate is published after AS_OF. Before the fix the earliest
    # later rate was borrowed for every day, so a past assessment used a
    # future price. Now the account is left out and flagged.
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: AS_OF + 1, rate: BigDecimal("1.10"))
    euros = cash(2_000, name: "Euros", currency: "EUR")
    cash(8_000, name: "Dollars")

    result = calculate
    line = result.line_items.find { |item| item.account_id == euros.id }

    assert_equal BigDecimal("8000"), result.zakatable_wealth
    assert_includes line.warnings, "missing_rate"
  end

  # --- Investments, debts and ownership ------------------------------------

  test "long-term shares count at the chosen 30% proxy: 10,000 -> 3,000 -> 75" do
    account = investment(10_000)
    ZakatAccountSetting.create!(user: @user, account: account, treatment: "long_term_equity")
    profile = Zakat::Profile.new(madhab: "contemporary", param_overrides: { "gold_grams" => "20", "long_term_equity_percent" => "30" })

    result = calculate(profile: profile)                         # nisab 20 g x 100 = 2,000

    assert_equal BigDecimal("3000"), result.zakatable_wealth     # 10,000 x 30%
    assert_equal BigDecimal("75"), result.zakat_due              # 3,000 x 0.025
  end

  test "debts: deducted where the madhab deducts them, ignored where it does not" do
    cash(10_000)
    card(2_000)

    hanbali = calculate(profile: Zakat::Profile.new(madhab: "hanbali"))
    shafii = calculate(profile: Zakat::Profile.new(madhab: "shafii"))

    assert_equal BigDecimal("8000"), hanbali.zakatable_wealth   # 10,000 - 2,000
    assert_equal BigDecimal("200"), hanbali.zakat_due           # 8,000 x 0.025
    assert_equal BigDecimal("10000"), shafii.zakatable_wealth
    assert_equal BigDecimal("250"), shafii.zakat_due
  end

  test "debts larger than assets leave nothing zakatable, never a negative amount" do
    cash(1_000)
    card(5_000)

    result = calculate(profile: Zakat::Profile.new(madhab: "hanbali"))

    assert_operator result.zakatable_wealth, :<=, 0
    assert_equal 0, result.zakat_due
  end

  test "a declared 50% share of a 10,000 shared account counts 5,000" do
    owner = @user.family.users.create!(email: "owner-#{SecureRandom.hex(3)}@example.com",
                                       password: "zakat-test-password-1", password_confirmation: "zakat-test-password-1")
    joint = zakat_cash_account(owner, balances: { HISTORY_FROM => 10_000 }, name: "Joint")
    joint.share_with!(@user)
    ZakatAccountSetting.create!(user: @user, account: joint, ownership_percent: 50)

    line = calculate.line_items.find { |item| item.account_id == joint.id }

    assert_equal BigDecimal("0.5"), line.ownership
    assert_equal BigDecimal("5000"), line.zakatable             # 10,000 x 50%
  end

  test "an account from another family never appears" do
    stranger = zakat_user
    theirs = zakat_cash_account(stranger, balances: { HISTORY_FROM => 99_000 }, name: "Theirs")
    cash(10_000)

    result = calculate

    assert_not result.line_items.any? { |item| item.account_id == theirs.id }
    assert_equal BigDecimal("10000"), result.zakatable_wealth
  end

  # --- Payments and past years ---------------------------------------------

  test "250 due less 100 paid leaves 150" do
    cash(10_000)
    ZakatPayment.create!(user: @user, paid_on: AS_OF - 5, amount: 100, currency: "USD")

    result = calculate

    assert_equal BigDecimal("250"), result.zakat_due
    assert_equal BigDecimal("100"), result.paid_toward_due
    assert_equal BigDecimal("150"), result.outstanding
  end

  test "a later withdrawal does not cancel zakat already due on the due date" do
    hawl_due = Zakat::Hijri.add_years(HISTORY_FROM, 1)
    cash_with_history(HISTORY_FROM => 10_000, hawl_due + 10 => 100)

    result = calculate

    assert_equal BigDecimal("250"), result.zakat_due            # assessed on hawl_due, at 10,000
  end

  # --- Monthly estimates ---------------------------------------------------

  test "monthly figures read each month's closing balance, and the current month uses as_of" do
    cash_with_history(HISTORY_FROM => 10_000, Date.new(2026, 3, 15) => 12_000)

    monthly = calculate.monthly
    february = monthly.find { |m| m[:month] == Date.new(2026, 2, 1) }
    march = monthly.find { |m| m[:month] == Date.new(2026, 3, 1) }

    assert_equal BigDecimal("10000"), february[:wealth]
    assert_equal BigDecimal("12000"), march[:wealth]
    assert_equal AS_OF, monthly.last[:date]
    assert monthly.all? { |m| m[:date] <= AS_OF }
  end

  # --- Profiles -------------------------------------------------------------

  test "all five profiles compute on the same records" do
    cash(10_000)

    Zakat::Profile::MADHABS.each do |madhab|
      result = calculate(profile: Zakat::Profile.new(madhab: madhab))
      assert_equal :due, result.status, madhab
      assert_equal BigDecimal("250"), result.zakat_due, madhab # cash above every nisab, no debts
    end
  end

  private
    def calculate(profile: Zakat::Profile.new(madhab: "contemporary", param_overrides: { "gold_grams" => "50" }))
      Zakat::Calculator.new(Zakat::Dataset.new(user: @user, as_of: AS_OF), profile: profile).result
    end

    def cash(amount, from: HISTORY_FROM, name: "Savings #{SecureRandom.hex(2)}", currency: "USD")
      zakat_cash_account(@user, balances: { from => amount }, name: name, currency: currency)
    end

    def cash_with_history(history)
      zakat_cash_account(@user, balances: history, name: "History #{SecureRandom.hex(2)}")
    end

    def card(amount)
      account = @user.family.accounts.create!(name: "Card #{SecureRandom.hex(2)}", accountable: CreditCard.new,
                                              balance: amount, currency: "USD", owner: @user)
      account.balances.create!(date: HISTORY_FROM, balance: amount, cash_balance: amount, start_cash_balance: amount,
                               currency: "USD", flows_factor: -1)
      account
    end

    def investment(amount)
      account = @user.family.accounts.create!(name: "Brokerage #{SecureRandom.hex(2)}", accountable: Investment.new,
                                              balance: amount, cash_balance: 0, currency: "USD", owner: @user)
      account.balances.create!(date: HISTORY_FROM, balance: amount, cash_balance: 0, start_cash_balance: 0,
                               start_non_cash_balance: amount, currency: "USD")
      account
    end
end
