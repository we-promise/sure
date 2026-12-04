require "test_helper"

class ZakatPaymentTest < ActiveSupport::TestCase
  test "a payment needs a date, a currency and an amount above zero" do
    payment = ZakatPayment.new(family: families(:dylan_family), paid_on: Date.new(2026, 3, 5), amount: 10, currency: "usd")

    assert payment.valid?
    assert_equal "USD", payment.currency
    assert_not ZakatPayment.new(family: families(:dylan_family), paid_on: Date.new(2026, 3, 5), amount: 0, currency: "USD").valid?
    assert_not ZakatPayment.new(family: families(:dylan_family), amount: 10, currency: "USD").valid?
  end

  test "payments for one hawl are found by its due date" do
    family = families(:dylan_family)
    family.zakat_payments.create!(paid_on: Date.new(2027, 2, 20), amount: 300, currency: "USD", hawl_due_date: Date.new(2027, 2, 18))

    assert_equal [ zakat_payments(:march_2026) ], family.zakat_payments.for_hawl(Date.new(2026, 3, 1)).to_a
  end

  test "the total converts each payment at the rate of the day it was paid" do
    family = families(:dylan_family)
    family.zakat_payments.create!(paid_on: Date.new(2026, 3, 6), amount: 100, currency: "EUR", hawl_due_date: Date.new(2026, 3, 1))
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 3, 6), rate: 1.1)

    assert_equal Money.new(360, "USD"), family.zakat_payments.for_hawl(Date.new(2026, 3, 1)).total_in("USD")
  end
end
