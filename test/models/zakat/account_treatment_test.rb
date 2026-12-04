require "test_helper"

class Zakat::AccountTreatmentTest < ActiveSupport::TestCase
  test "weights follow the profile" do
    hanafi = Zakat::Profile.new(madhab: "hanafi")
    contemporary = Zakat::Profile.new(madhab: "contemporary")

    assert_equal 1, Zakat::AccountTreatment.weight_for("cash", contemporary)
    assert_equal 1, Zakat::AccountTreatment.weight_for("jewelry", hanafi)
    assert_equal 0, Zakat::AccountTreatment.weight_for("jewelry", contemporary)
    assert_equal BigDecimal("0.3"), Zakat::AccountTreatment.weight_for("long_term_equity", contemporary)
    assert_equal 1, Zakat::AccountTreatment.weight_for("retirement", hanafi)
    assert_equal BigDecimal("0.7"), Zakat::AccountTreatment.weight_for("retirement", contemporary)
    assert_equal 0, Zakat::AccountTreatment.weight_for("exempt", hanafi)
  end
end
