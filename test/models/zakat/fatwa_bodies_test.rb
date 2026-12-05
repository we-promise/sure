require "test_helper"

class Zakat::FatwaBodiesTest < ActiveSupport::TestCase
  test "every body has an official https page and a name in both languages" do
    assert Zakat::FatwaBodies.all.any?

    Zakat::FatwaBodies.all.each do |body|
      assert body.url.start_with?("https://"), body.key
      assert body.name.present?
      assert_equal body.name_ar, body.name_for(:ar)
      assert_equal body.name, body.name_for(:en)
    end
  end
end
