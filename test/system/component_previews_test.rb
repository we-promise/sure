require "application_system_test_case"

class ComponentPreviewsTest < ApplicationSystemTestCase
  test "browses native component previews with application styling" do
    visit "/design-system"
    assert_selector "a[href='/design-system/preview/detail_row_component/default']"
    find("a[href='/design-system/preview/detail_row_component/default']").click
    assert_text "TARGET 00023 SAN MATEO CA"
    assert_title "Component Preview"

    visit "/design-system/preview/alert_component/default?theme=dark&message=Preview+alert"
    assert_selector "html[data-theme='dark']"
    assert_text "Preview alert"
  end
end
