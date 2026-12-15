require "test_helper"

class DS::DateInputTest < ViewComponent::TestCase
  test "renders a labelled date field with the filter-bar chrome" do
    render_inline(DS::DateInput.new(name: "start_date", value: Date.new(2026, 11, 3), aria_label: "From"))

    assert_selector "input[type=date][name=start_date][id=start_date][value='2026-11-03'][aria-label=From]"
    assert_selector "input.h-10.rounded-md.border.border-secondary.bg-container.focus-ring"
  end

  test "an empty value leaves the field blank" do
    render_inline(DS::DateInput.new(name: "end_date", aria_label: "To"))

    assert_selector "input[type=date][name=end_date]"
    assert_no_selector "input[value]"
  end

  test "class sizes it in its row and other options reach the input" do
    render_inline(DS::DateInput.new(name: "on", aria_label: "On", class: "sm:w-40", id: "filter_on", max: "2026-12-31"))

    assert_selector "input.h-10.sm\\:w-40[id=filter_on][max='2026-12-31']"
  end
end
