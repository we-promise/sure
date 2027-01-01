require "test_helper"

class PortfoliosRiskAdjustedTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @family = @user.family
    enable_preview(@user)
    sign_in @user
    ensure_tailwind_build
  end

  # Volatility counts a day with nothing held as a zero return and the two
  # ratios leave it out, so both cards say so, and so does the banner that
  # counts such days -- but only while the ratios are on the page.
  test "the section says sharpe and sortino leave out days with nothing held" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([ Date.current ])
    Portfolio::Performance.any_instance.stubs(:valuation_tracked_in_scope?).returns(false)
    Portfolio::Performance.any_instance.stubs(:sharpe).returns(nil)
    Portfolio::Performance.any_instance.stubs(:sortino).returns(nil)
    banner_note = I18n.t("portfolios.performance.suppressed_days_ratios")
    @family.update!(risk_free_rate_percent: 4)

    get portfolio_path
    assert_response :success
    assert_not_includes response.body, banner_note, "no ratio is shown"

    Portfolio::Performance.any_instance.stubs(:sharpe).returns(BigDecimal("0.36"))
    get portfolio_path
    assert_includes response.body, banner_note

    hints = css_select("#portfolio-performance .grid > div").to_h { |card| [ card.at_css("span").text.strip, card.text ] }
    [ :sharpe, :sortino ].each do |key|
      hint = hints.fetch(I18n.t("portfolios.performance.#{key}"))
      assert_includes hint, "Days with nothing held are left out."
      assert_not_includes hint, "zero return"
    end
  end

  # With an account whose flows are unknown the ratios are withheld, and the
  # cards say why rather than reading as an ordinary missing figure. Both
  # sides from the same page.
  test "the sharpe and sortino cards say why they are withheld when flows are unknown" do
    @family.update!(risk_free_rate_percent: 4)
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])
    why = I18n.t("portfolios.performance.risk_adjusted_flows_unknown")
    card_text = -> { css_select("#portfolio-performance .grid > div").select { |card| card.at_css("span").text.strip == I18n.t("portfolios.performance.sharpe") }.map(&:text).join }

    Portfolio::Performance.any_instance.stubs(:valuation_tracked_in_scope?).returns(true)
    get portfolio_path
    assert_response :success
    assert_includes card_text.call, why

    # Flows not yet known, but no account valued by hand: no reason given.
    Portfolio::Performance.any_instance.stubs(:flows_known?).returns(false)
    Portfolio::Performance.any_instance.stubs(:valuation_tracked_in_scope?).returns(false)
    get portfolio_path
    assert_response :success
    assert_includes card_text.call, I18n.t("portfolios.performance.sharpe_hint")
    assert_not_includes card_text.call, why
  end

  # Until the family sets a rate there is nothing to measure against: the two
  # cards are not shown, and a prompt says where to set one. Only an admin can
  # set it, so only an admin is linked to the setting.
  test "sharpe and sortino are replaced by a prompt until a risk-free rate is set" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    labels = css_select("#portfolio-performance .grid > div span").map { |span| span.text.strip }
    assert_equal 6, labels.size
    assert_not_includes labels, I18n.t("portfolios.performance.sharpe")
    assert_not_includes labels, I18n.t("portfolios.performance.sortino")
    assert_select "#portfolio-risk-free-rate-prompt", text: /#{Regexp.escape(I18n.t("portfolios.performance.risk_free_rate_prompt"))}/
    assert_select "#portfolio-risk-free-rate-prompt a[href=?]", settings_preferences_path

    member = users(:family_member)
    enable_preview(member)
    accounts(:investment).share_with!(member, permission: "read_only", include_in_finances: true)
    sign_in member
    get portfolio_path

    assert_response :success
    assert_select "#portfolio-risk-free-rate-prompt", text: /#{Regexp.escape(I18n.t("portfolios.performance.risk_free_rate_prompt_member"))}/
    assert_select "#portfolio-risk-free-rate-prompt a", count: 0
  end

  private
    def enable_preview(user)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    end
end
