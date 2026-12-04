require "test_helper"

class Zakah::ResultViewTest < ActionView::TestCase
  helper ZakahHelper

  RATE_FATWA = "https://www.islamweb.net/en/fatwa/470932/".freeze

  setup do
    @anniversary = Date.new(2026, 3, 14)
  end

  test "a due result shows the amount, the valuation date and the rate" do
    html = render_result(status: :due, due: Money.new(250, "USD"), anniversary_on: @anniversary, gaps: [])

    assert_includes html, "$250.00"
    assert_includes html, I18n.t("zakah.result.valued_on", date: I18n.l(@anniversary, format: :long))
    assert_includes html, I18n.t("zakah.result.rate_of_net", rate: "2.5%")
    assert_not_includes html, I18n.t("zakah.estimate_incomplete")
    assert_rate_fatwa_linked html
  end

  test "a result below nisab says no zakah is due" do
    html = render_result(status: :below_nisab, due: nil, anniversary_on: @anniversary, gaps: [])

    assert_includes html, ERB::Util.html_escape(I18n.t("zakah.result.below_nisab"))
    assert_not_includes html, "$"
    assert_rate_fatwa_linked html
  end

  test "a pending hawl shows when it completes and no amount" do
    html = render_result(status: :hawl_pending, due: nil, anniversary_on: @anniversary, gaps: [])

    assert_includes html, I18n.t("zakah.result.hawl_pending", date: I18n.l(@anniversary, format: :long))
    assert_not_includes html, "$"
    assert_rate_fatwa_linked html
  end

  test "an incomplete result lists its gaps" do
    gaps = [ Zakah::Gap::NOT_BUILT, Zakah::Gap.new(reason: :missing_amount, subject: :nisab_threshold) ]

    html = render_result(status: :incomplete, due: nil, anniversary_on: nil, gaps: gaps)

    assert_includes html, I18n.t("zakah.estimate_incomplete")
    assert_includes html, I18n.t("zakah.gaps.not_built")
    assert_includes html, I18n.t("zakah.gaps.missing_amount")
    assert_rate_fatwa_linked html
  end

  private
    def render_result(**attributes)
      render partial: "zakah/result",
             locals: { result: Zakah::Calculator::Result.new(**attributes), rules: Zakah::Madhabs::Islamweb.new }
    end

    def assert_rate_fatwa_linked(html)
      assert_includes html, %(href="#{RATE_FATWA}")
    end
end
