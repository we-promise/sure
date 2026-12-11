require "test_helper"

class DS::SettingRowTest < ViewComponent::TestCase
  test "the control goes under the text on a phone and beside it from sm up" do
    render_inline(DS::SettingRow.new) { "Threshold" }

    classes = page.find("div")[:class].split
    assert_includes classes, "flex-col"
    assert_includes classes, "sm:flex-row"
    assert_includes classes, "sm:justify-between"
    assert_text "Threshold"
  end

  test "extra classes and attributes go on the row" do
    render_inline(DS::SettingRow.new(class: "pl-6", data: { testid: "row" })) { "Grace" }

    row = page.find("div[data-testid='row']")
    assert_includes row[:class].split, "pl-6"
  end
end
