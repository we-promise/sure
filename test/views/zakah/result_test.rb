require "test_helper"

class Zakah::ResultViewTest < ActionView::TestCase
  helper ZakahHelper

  test "an unbuilt step keeps its notice when its inputs are complete" do
    comparison = Zakah::Calculator::Comparison.new(status: :at_or_above_nisab, gaps: [])

    html = render partial: "zakah/result", locals: { comparison: comparison, rules: Zakah::Madhabs::Islamweb.new }

    assert_includes html, I18n.t("zakah.gaps.not_built")
  end
end
