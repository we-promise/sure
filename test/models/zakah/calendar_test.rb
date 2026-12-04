require "test_helper"

class Zakah::CalendarTest < ActiveSupport::TestCase
  test "for builds the registered calendar" do
    assert_instance_of Zakah::Calendars::UmmAlQura, Zakah::Calendar.for(:umm_al_qura)
    assert_equal [ :umm_al_qura ], Zakah::Calendar.keys
  end

  test "for raises on an unknown key" do
    assert_raises(KeyError) { Zakah::Calendar.for(:civil_tabular) }
  end

  test "every madhab names a registered calendar" do
    Zakah::Madhab.keys.each do |key|
      assert_includes Zakah::Calendar.keys, Zakah::Madhab.for(key).hawl.value.fetch(:calendar), key
    end
  end
end
