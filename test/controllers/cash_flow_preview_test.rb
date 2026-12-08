require "test_helper"

class CashFlowPreviewTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "preview opt-in adds the web chart below identical legacy chart data" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    get root_path
    assert_response :success
    assert_select "#cashflow-preview", count: 0
    assert_select "[data-controller='cash-flow']", count: 0
    legacy = css_select("[data-controller='sankey-chart']").map { |chart| chart["data-sankey-chart-data-value"] }
    assert_equal 2, legacy.length

    # Preview features alone no longer render the comparison chart: it takes the
    # explicit per-user opt-in on top of them.
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    get root_path
    assert_response :success
    assert_select "#cashflow-preview", count: 0

    enable_preview_chart

    get root_path
    assert_response :success
    assert_select "#cashflow-sankey-chart + form[action='#{dashboard_preferences_path}'] + #cashflow-preview", count: 1
    assert_select "#cashflow-preview [data-controller='preview-sankey-chart']", count: 2
    assert_select "#cashflow-preview [data-cash-flow-url-value*='/dashboard/cash_flow?']", count: 1
    assert_equal legacy, css_select("[data-controller='sankey-chart']").map { |chart| chart["data-sankey-chart-data-value"] }
  end

  test "a family member's preview opt-in does not expose the preview to this user" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    enable_preview_chart(@user.family.users.where.not(id: @user.id).first)

    get root_path

    assert_response :success
    assert_select "#cashflow-preview", count: 0
  end

  private
    # The experimental Sankey comparison chart is opt-in on top of preview
    # features, so it renders only when the user has both enabled.
    def enable_preview_chart(user = @user)
      user.update!(preferences: (user.preferences || {}).merge(
        "preview_features_enabled" => true,
        "cashflow_preview_enabled" => true
      ))
    end
end
