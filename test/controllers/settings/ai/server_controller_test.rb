require "test_helper"

class Settings::Ai::ServerControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
  end

  test "only whoever manages the server reaches it" do
    with_self_hosting do
      sign_in users(:empty)   # a family admin on a server with several households
      get settings_ai_server_url
      assert_redirected_to settings_ai_features_url

      sign_in users(:family_member)
      get settings_ai_server_url
      assert_redirected_to accounts_url
    end
  end

  test "a provider whose calls have no price says so, not $0" do
    LlmUsage.create!(family: families(:dylan_family), provider: "gpu", model: "qwen3-8b", operation: "chat", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2)

    get settings_ai_server_url
    assert_select "#providers li", text: /gpu.*No price/m
    assert_select "#providers li", text: /openai.*\$0\.00 this month/m
  end

  test "each provider shows its spend against its limit, and agents have a list of their own" do
    ai_endpoints(:openai).update!(monthly_cost_cap: 50)
    LlmUsage.create!(family: families(:dylan_family), provider: "openai", model: "gpt-4.1-mini", operation: "chat",
                     prompt_tokens: 1, completion_tokens: 1, total_tokens: 2, estimated_cost: 12.4)

    get settings_ai_server_url

    assert_response :success
    assert_includes response.body, "$12.40 of $50.00 this month"
    assert_select "#providers li", text: /agent/, count: 0
    assert_select "#agents li", text: /openclaw\/main/
    assert_select "#chat ol li", count: 1
  end

  test "features come in the one order, and one that uses chat's models shows only the switch" do
    Setting.ai_own_model_features = %w[categorize]
    Ai::Config.expire

    get settings_ai_server_url

    assert_equal Ai::Routes::PAGE_FEATURES.map(&:to_s), css_select("section[aria-labelledby$=_heading]").pluck("id")
    assert_select "#categorize ol li", text: /gpt-4.1-mini/
    assert_select "#bill_setup ol", count: 0
    assert_select "#bill_setup input[role=switch][checked]"
    assert_not_includes css_select("#bill_setup").text, "gpt-4.1-mini"
  end

  test "it says when none of chat's models can do what follows it" do
    ai_models(:gpt_mini).update!(capabilities: %w[tools streaming])
    Setting.ai_own_model_features = []
    Ai::Config.expire

    get settings_ai_server_url

    assert_includes css_select("#bill_setup").text, I18n.t("settings.ai.routes.models.chat_cannot")
    assert_includes css_select("#extract_pdf").text, I18n.t("settings.ai.routes.models.chat_cannot_read_pdf")
  end

  test "Thinking shows only for a model that can think, with the levels it takes" do
    ai_models(:qwen).update!(capabilities: %w[tools streaming thinking])
    AiRoute.create!(feature: "chat", position: 2, ai_model: ai_models(:qwen), reasoning_effort: "xhigh")

    get settings_ai_server_url

    assert_select "#chat select[name=reasoning_effort]", count: 1
    assert_equal [ "Model's default", "Off", "Low", "Medium", "High", "Xhigh" ], css_select("#chat select[name=reasoning_effort] option").map(&:text)
  end

  test "every control has an id and a name of its own" do
    Setting.ai_own_model_features = %w[categorize detect_merchants bill_setup extract_pdf]
    Ai::Config.expire
    get settings_ai_server_url

    ids = css_select("[id]").map { _1["id"] }
    assert_empty ids.tally.select { |_, count| count > 1 }.keys
    names = css_select("main button[aria-label], main a[aria-label], main input[aria-label], main select[aria-label]").pluck("aria-label")
    assert_empty names.tally.select { |_, count| count > 1 }.keys
  end

  %w[config_file legacy_env].each do |source|
    test "under #{source} it shows plain values and no control" do
      Setting.ai_config_source = source
      Ai::Config.expire

      get settings_ai_server_url

      assert_response :success
      assert_includes response.body, I18n.t("settings.ai.read_only_banner.#{source}_title")
      assert_select "main form[action*='/settings/ai/']:not([action*='/settings/ai/families/']):not([action$='/settings/ai/health'])", count: 0
      assert_includes css_select("#bill_setup").text, I18n.t("settings.ai.routes.feature.same_as_chat")
    ensure
      Setting.ai_config_source = "ui"
    end
  end

  test "an empty server says so and offers a provider" do
    [ AiRoute, AiModel, AiEndpoint ].each(&:delete_all)
    Ai::Config.expire

    get settings_ai_server_url

    assert_includes response.body, I18n.t("settings.ai.server.show.nothing_yet")
    assert_select "a[href=?]", new_settings_ai_endpoint_path
    assert_select "#chat", count: 0
  end

  test "an agent listed with two models has a row for each" do
    AiRoute.create!(feature: "chat", position: 5, ai_model: AiModel.create!(ai_endpoint: ai_endpoints(:agent), name: "openclaw/money"))

    get settings_ai_server_url

    assert_includes css_select("#agents").text, "1  "
    assert_includes css_select("#agents").text, "2  "
  end

  test "with only an agent, it doesn't say nothing is set up" do
    AiRoute.where.not(ai_model: ai_models(:openclaw)).delete_all
    AiEndpoint.where(agent: false).destroy_all

    get settings_ai_server_url

    assert_not_includes css_select("main").text, I18n.t("settings.ai.server.show.nothing_yet")
  end

  test "each provider's row says what uses it" do
    get settings_ai_server_url

    rows = css_select("#providers li").map { _1.text.squish }
    assert rows.any? { _1.include?("embed") && _1.include?("Used by Documents") }
    assert rows.any? { _1.include?("jev") && _1.include?("Used by Categories comparison") }
    assert rows.any? { _1.include?("gpu") && _1.include?("Not used by any feature yet") }
  end

  test "with one household, AI features is where models are chosen, and there are no household limits" do
    alone!

    get settings_ai_server_url

    assert_select "#categorize", count: 0
    assert_select "#households", count: 0
    assert_select "a[href=?]", settings_ai_features_path

    families(:dylan_family).update!(ai_operator_cost_cap: 5)
    get settings_ai_server_url
    assert_select "#households", count: 1
  end

  test "a super admin sees each household's spend on the server's keys, never its own keys or spend on them" do
    family = families(:dylan_family)
    LlmUsage.create!(family:, provider: "openai", model: "gpt-4.1-mini", operation: "chat", estimated_cost: 3.10)
    LlmUsage.create!(family:, family_key: true, provider: "openai", model: "gpt-4.1-mini", operation: "chat", estimated_cost: 8.40)
    family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "family-key")

    get settings_ai_server_url

    assert_includes css_select("#households").text, "$3.10"
    assert_not_includes response.body, "$8.40"
    assert_not_includes response.body, "family-key"
  end

  private
    def alone! = Family.any_instance.stubs(:only_household?).returns(true)
end
