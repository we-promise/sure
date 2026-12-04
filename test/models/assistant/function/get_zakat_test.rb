require "test_helper"

class Assistant::Function::GetZakatTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @fn = Assistant::Function::GetZakat.new(@user)
  end

  test "is registered for the assistant" do
    assert_includes Assistant.function_classes(@user), Assistant::Function::GetZakat
  end

  test "to_definition returns a valid shape" do
    definition = @fn.to_definition

    assert_equal "get_zakat", definition[:name]
    assert_equal "object", definition[:params_schema][:type]
    assert_equal %w[shafii hanafi], definition[:params_schema][:properties][:madhab][:enum]
  end

  test "returns the signed-in user's estimate with rules and sources" do
    Zakat::Calculator.any_instance.stubs(:result).returns(Zakat::Result.sample(currency: "USD"))

    payload = @fn.call({})

    assert payload[:estimate_only]
    assert_equal :due, payload[:status]
    assert_equal :shafii, payload[:madhab]
    assert payload[:accounts].any? { |a| a[:rule] == "R13" }
    assert payload[:rules].any? { |r| r[:id] == "R1" && r[:sources].any? }
  end

  test "previews another preset and ignores unknown values" do
    @user.expects(:zakat_result).with(madhab: "hanafi").returns(Zakat::Result.sample(madhab: :hanafi, currency: "USD"))
    assert_equal :hanafi, @fn.call({ "madhab" => "hanafi" })[:madhab]

    @user.expects(:zakat_result).with(madhab: nil).returns(Zakat::Result.sample(currency: "USD"))
    @fn.call({ "madhab" => "maliki" })
  end
end
