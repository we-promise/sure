require "test_helper"

class TextDirectionTest < ActiveSupport::TestCase
  test "right-to-left languages are matched by their primary subtag" do
    %w[ar fa he ug ur he-IL ar-EG].each { |locale| assert TextDirection.rtl?(locale), locale }
    %w[en fr pt-BR zh-CN].each { |locale| assert_not TextDirection.rtl?(locale), locale }
  end

  test "direction defaults to the current locale" do
    assert_equal "ltr", TextDirection.of

    I18n.with_locale(:he) do
      assert_equal "rtl", TextDirection.of
    end
  end
end
