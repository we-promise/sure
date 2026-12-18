require "test_helper"

class Settings::Ai::RoutesControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
  end

  test "a save replaces the feature's list in the submitted order" do
    post_list(:categorize, ai_models(:qwen), ai_models(:gpt_mini))

    assert_redirected_to settings_ai_server_url(anchor: "categorize")
    assert_equal %w[qwen3-8b gpt-4.1-mini], names_for(:categorize)
    assert_equal [ 0, 1 ], AiRoute.where(feature: "categorize").order(:position).pluck(:position)
  end

  test "merchants' list is saved for finding and enhancing merchants alike" do
    post_list(:detect_merchants, ai_models(:qwen))

    assert_equal %w[qwen3-8b], names_for(:detect_merchants)
    assert_equal %w[qwen3-8b], names_for(:enhance_merchants)
  end

  test "a merchants save keeps the enhancing prompt of a model it keeps" do
    AiRoute.where(feature: "enhance_merchants").delete_all
    AiRoute.create!(feature: "enhance_merchants", position: 0, ai_model: ai_models(:qwen), prompt: "enhance_merchants_simple")

    post_list(:detect_merchants, ai_models(:gpt_mini), ai_models(:qwen))

    assert_equal [ [ "gpt-4.1-mini", nil ], [ "qwen3-8b", "enhance_merchants_simple" ] ],
                 AiRoute.where(feature: "enhance_merchants").order(:position).map { [ _1.ai_model.name, _1.prompt ] }
  end

  test "a model without what the feature needs is refused" do
    post_list(:chat, ai_models(:nomic))

    assert_match(/can't do this feature/, flash[:alert])
    assert_equal %w[gpt-4.1-mini openclaw/main], names_for(:chat)
  end

  test "saving chat's models keeps its agents, and reordering agents keeps its models" do
    other = AiModel.create!(ai_endpoint: ai_endpoints(:agent), name: "openclaw/money")
    AiRoute.create!(feature: "chat", position: 2, ai_model: other)

    post_list(:chat, ai_models(:qwen))
    assert_equal %w[qwen3-8b openclaw/main openclaw/money], names_for(:chat)

    patch settings_ai_route_url(:chat), params: { agents: "1", entries: { "0" => { ai_model_id: other.id }, "1" => { ai_model_id: ai_models(:openclaw).id } } }
    assert_equal %w[qwen3-8b openclaw/money openclaw/main], names_for(:chat)
  end

  test "a moved agent's menu has the focus again" do
    other = AiModel.create!(ai_endpoint: ai_endpoints(:agent), name: "openclaw/money")
    AiRoute.create!(feature: "chat", position: 2, ai_model: other)

    patch settings_ai_route_url(:chat), as: :turbo_stream,
          params: { agents: "1", focus: other.id, entries: { "0" => { ai_model_id: other.id }, "1" => { ai_model_id: ai_models(:openclaw).id } } }

    assert_select "#agents li:first-child button[autofocus]", 1
    assert_select "#agents button[autofocus]", 1
  end

  test "a feature turned back to its own list has the one it had" do
    post_list(:bill_setup, ai_models(:qwen))

    patch follow_chat_settings_ai_route_url(:bill_setup), params: { follow_chat: "1" }
    assert_equal %w[gpt-4.1-mini], in_force(:bill_setup)
    patch follow_chat_settings_ai_route_url(:bill_setup), params: { follow_chat: "0" }
    assert_equal %w[qwen3-8b], in_force(:bill_setup)

    patch follow_chat_settings_ai_route_url(:chat), params: { follow_chat: "1" }
    assert_response :not_found
  end

  test "thinking is saved for one model, without touching the list" do
    thinker = AiModel.create!(ai_endpoint: ai_endpoints(:gpu), name: "thinker", capabilities: %w[tools streaming structured_output thinking])
    post_list(:detect_merchants, ai_models(:gpt_mini), thinker)

    patch thinking_settings_ai_route_url(:detect_merchants), params: { model: thinker.id, reasoning_effort: "low" }
    assert_equal [ nil, "low" ], AiRoute.in_order(:detect_merchants).map(&:reasoning_effort)
    assert_equal [ nil, "low" ], AiRoute.in_order(:enhance_merchants).map(&:reasoning_effort), "the features that share the list"

    patch thinking_settings_ai_route_url(:detect_merchants), params: { model: thinker.id, reasoning_effort: "" }
    assert_equal [ nil, nil ], AiRoute.in_order(:detect_merchants).map(&:reasoning_effort)

    patch thinking_settings_ai_route_url(:detect_merchants), params: { model: ai_models(:gpt_mini).id, reasoning_effort: "low" }
    assert flash[:alert].present?, "a model that can't think takes no level"
  end

  test "a change redraws only its own row, and chat's redraws every feature that may follow it" do
    Setting.ai_own_model_features = %w[categorize]
    patch settings_ai_route_url(:categorize), params: { entries: { "0" => { ai_model_id: ai_models(:qwen).id } }, focus: ai_models(:qwen).id }, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :success
    assert_equal %w[models_categorize], css_select("turbo-stream").pluck("target")
    assert_includes response.body, "autofocus"

    patch settings_ai_route_url(:chat), params: { entries: { "0" => { ai_model_id: ai_models(:qwen).id } } }, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_equal Ai::Routes::PAGE_FEATURES.map { "models_#{_1}" } + %w[agents], css_select("turbo-stream").pluck("target")
  end

  test "the options save tool rounds, the timeout and local chat first" do
    patch settings_ai_options_url, params: { options: { ai_max_tool_rounds: "4", ai_response_timeout: "120", ai_local_chat_first: "1" } }

    config = Ai::Config.from_tables
    assert_equal [ 4, 120, true ], [ config.max_tool_rounds, config.response_timeout, config.local_chat_first ]

    patch settings_ai_options_url, params: { options: { ai_response_timeout: "5" } }
    assert_equal 120, Ai::Config.from_tables.response_timeout
  ensure
    Setting.ai_local_chat_first = false
  end

  test "the comparison route has its own section, where the super admin sets how often it runs" do
    get settings_ai_routes_url
    assert_select "#shadow_categorize input[name='options[ai_shadow_rates][categorize]']"
    assert_select "h2", text: I18n.t("settings.ai.routes.index.shadow_title", feature: "Categories")

    patch settings_ai_options_url, params: { options: { ai_shadow_rates: { categorize: "0.2" } } }
    assert_redirected_to settings_ai_routes_url(anchor: "shadow_categorize")
    assert_equal 0.2, Ai::Config.from_tables.shadow_rate(:categorize)

    patch settings_ai_options_url, params: { options: { ai_shadow_rates: { categorize: "2" } } }
    assert_equal I18n.t("settings.ai.options.update.invalid_rate"), flash[:alert]
    assert_equal 0.2, Ai::Config.from_tables.shadow_rate(:categorize)

    patch settings_ai_options_url, params: { options: { ai_shadow_rates: { categorize: "0" } } }
    assert_equal({}, Ai::Config.from_tables.shadow_rates)
  ensure
    Setting.ai_shadow_rates = {}
  end

  test "the comparison route saves like any other, and can't copy chat's" do
    post_list(:shadow_categorize, ai_models(:qwen))
    assert_equal [ ai_models(:qwen).id ], AiRoute.where(feature: "shadow_categorize").pluck(:ai_model_id)

    post copy_chat_settings_ai_route_url(:shadow_categorize)
    assert_response :not_found
  end

  test "under the AI config file a route save is refused" do
    Setting.ai_config_source = "config_file"

    post_list(:categorize, ai_models(:qwen))

    assert_response :forbidden
    assert_equal %w[gpt-4.1-mini], names_for(:categorize)
  ensure
    Setting.ai_config_source = "ui"
  end

  private
    def in_force(feature) = Ai::Config.from_tables.routes_for(feature).map { _1.model.name }

    def post_list(feature, *models)
      patch settings_ai_route_url(feature), params: { entries: models.each_with_index.to_h { |model, index| [ index.to_s, { ai_model_id: model.id } ] } }
    end

    def names_for(feature) = AiRoute.where(feature:).order(:position).map { _1.ai_model.name }
end
