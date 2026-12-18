require "test_helper"

class Settings::Ai::BannersControllerTest < ActionDispatch::IntegrationTest
  BANNER = "[data-testid='ai-stopped-banner']".freeze

  setup { sign_in users(:family_admin) }

  test "a family admin sees on every page that a feature stopped, and why" do
    get root_url
    assert_select BANNER, count: 0

    mark_categorize_down
    get root_url

    assert_select BANNER, count: 1, text: /Categories is unavailable: openai can't be reached/
    assert_select "#{BANNER} a[href='#{settings_ai_features_path(anchor: "categorize")}']"
    assert_select "#{BANNER} p", text: /Chat/, count: 0
  end

  test "a member never sees it" do
    mark_categorize_down
    sign_in users(:family_member)

    get root_url

    assert_select BANNER, count: 0
  end

  test "a feature nobody set up shows no banner, only its row" do
    use_no_ai

    get root_url

    assert_select BANNER, count: 0
  end

  test "dismissing it lasts until the next sign-in, and a new problem still shows" do
    mark_categorize_down
    delete settings_ai_banner_url
    get root_url
    assert_select BANNER, count: 0

    families(:dylan_family).then { _1.update!(ai_consents: _1.ai_consents.merge("embed" => _1.ai_consents["embed"].merge("sends" => []))) }
    get root_url
    assert_select BANNER, count: 1

    delete settings_ai_banner_url
    delete session_url(users(:family_admin).sessions.last)
    sign_in users(:family_admin)
    get root_url
    assert_select BANNER, count: 1
  end

  test "the row says the feature is down" do
    mark_categorize_down

    get settings_ai_features_url

    assert_select "#categorize", text: /openai can't be reached/
    assert_select "#categorize", text: /#{I18n.t("settings.ai.features.row.state.down")}/
  end

  private
    def mark_categorize_down
      use_ai_routes(chat: %w[gpu/qwen3-8b], bill_setup: %w[gpu/qwen3-8b], extract_pdf: %w[gpu/qwen3-8b], detect_merchants: %w[gpu/qwen3-8b])
      Ai::DownMarks.mark(Ai::Config.current.routes_for(:categorize).first, Ai::Error::Unreachable.new("refused"))
    end
end
