require "test_helper"

class FitrHelperTest < ActionView::TestCase
  include ApplicationHelper

  test "cash is rounded half up to the currency's minor unit" do
    assert_equal "₪10.01", fitr_amount(BigDecimal("10.005"), currency: "ILS")
    assert_equal "₪10.00", fitr_amount(BigDecimal("10.0049"), currency: "ILS")
    assert_equal "₪50.00", fitr_amount(BigDecimal("50"), currency: "ILS")
    assert_equal "¥334", fitr_amount(BigDecimal("333.5"), currency: "JPY")
    assert_equal "¥333", fitr_amount(BigDecimal("333.4999"), currency: "JPY")
    assert_equal "د.ك1.235", fitr_amount(BigDecimal("1.2345"), currency: "KWD")
  end

  test "says when showing cash rounds it" do
    assert fitr_rounded_for_display?(BigDecimal("10.005"), "ILS")
    assert_not fitr_rounded_for_display?(BigDecimal("10.5"), "ILS")
    assert fitr_rounded_for_display?(BigDecimal("333.5"), "JPY")
    assert_not fitr_rounded_for_display?(BigDecimal("1.234"), "KWD")
    assert_not fitr_rounded_for_display?(nil, "ILS")
  end

  test "quantities in kg or g without trailing zeros" do
    assert_equal "12.5 kg", fitr_amount(BigDecimal("12.500"), unit: "kg")
    assert_equal "0.125 kg", fitr_amount(BigDecimal("0.125"), unit: "kg")
    assert_equal "2,500 g", fitr_amount(BigDecimal("2500"), unit: "g")
    assert_equal "5 kg", fitr_amount(BigDecimal("5.000"), unit: "kg")
    assert_equal I18n.t("fitr.none"), fitr_amount(nil, unit: "kg")
  end

  test "a payment in its own unit or currency, and figures in the season's" do
    assert_equal "500 g", fitr_payment_amount(FitrPayment.new(quantity: BigDecimal("500"), unit: "g"))
    assert_equal "₪10.01", fitr_payment_amount(FitrPayment.new(amount: BigDecimal("10.005"), currency: "ILS"))
    assert_equal "0.5 kg", fitr_season_amount(FitrSeason.new(giving_method: "food", unit: "kg", currency: "ILS"), BigDecimal("0.5"))
    assert_equal "₪0.50", fitr_season_amount(FitrSeason.new(giving_method: "cash", unit: "kg", currency: "ILS"), BigDecimal("0.5"))
  end

  test "each status has a tone" do
    assert_equal %i[neutral warning info success], %i[draft pending partially_paid completed].map { |status| fitr_status_tone(status) }
  end

  test "a field's errors sit under it and the field points at them" do
    person = FitrPerson.new(name: "")
    person.validate

    assert_equal({ invalid: true, describedby: "fitr_person_name_error" }, fitr_field_aria(person, :name))
    assert_equal({}, fitr_field_aria(person, :active))
    assert_includes fitr_field_error(person, :name), "id=\"fitr_person_name_error\""
    assert_nil fitr_field_error(person, :active)
    assert_not_includes fitr_form_errors(person, %i[name relationship]), "Name can't be blank"
  end
end
