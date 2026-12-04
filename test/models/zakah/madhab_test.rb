require "test_helper"

class Zakah::MadhabTest < ActiveSupport::TestCase
  test "for builds the registered madhab" do
    assert_instance_of Zakah::Madhabs::Islamweb, Zakah::Madhab.for("islamweb")
    assert_equal [ "islamweb" ], Zakah::Madhab.keys
  end

  test "for raises on an unknown key" do
    assert_raises(KeyError) { Zakah::Madhab.for("hanafi") }
  end
end
