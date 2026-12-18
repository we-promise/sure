require "test_helper"

class Settings::Ai::RoutesControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
  end

  test "the routes page lists the features in the one order, and says when one has no model" do
    AiRoute.where(feature: "bill_setup").delete_all

    get settings_ai_routes_url

    assert_response :success
    names = css_select("h2").map { _1.text.strip }
    expected = %w[Chat Categories Merchants Bills].push("PDF import")
    assert_equal expected, names & expected
    bills = css_select("section").find { |section| section.at_css("h2")&.text&.strip == "Bills" }
    assert_includes bills.at_css("h2").parent.text, I18n.t("settings.ai.routes.feature.status.no_model")
    chat = css_select("section").find { |section| section.at_css("h2")&.text&.strip == "Chat" }
    assert_not_includes chat.at_css("h2").parent.text, I18n.t("settings.ai.routes.feature.status.no_model")
  end

  test "chat's section says every conversation uses the route, and no other section does" do
    get settings_ai_routes_url

    note = I18n.t("settings.ai.routes.feature.chat_note")
    chat = css_select("section").find { |section| section.at_css("h2")&.text&.strip == "Chat" }
    assert_includes chat.text, note
    assert_equal 1, response.body.scan(note).size
  end

  test "every field on the page has an id of its own, and the chat-first switch is named by its row" do
    get settings_ai_routes_url

    ids = css_select("[id]").map { _1["id"] }
    assert_empty ids.tally.select { |_, count| count > 1 }.keys
    switch = css_select("input[name='options[ai_local_chat_first]'][role=switch]").sole
    assert_equal I18n.t("settings.ai.routes.index.local_chat_first"), css_select("##{switch["aria-labelledby"]}").sole.text.strip
    advanced = css_select("form[action='#{settings_ai_route_path(:chat)}'] fieldset").first
    assert_equal %w[entries[0][json_mode] entries[0][prompt]], advanced.css("select, input").first(2).pluck("name")
    assert_empty advanced.css("[id]").pluck("id").grep(/[\[\]]/), "Turbo's morph can't look up an id with brackets"
    assert_empty advanced.css("label").pluck("for") - advanced.css("[id]").pluck("id"), "a label names no field"
  end

  test "a save replaces the feature's list in the submitted order" do
    post_list(:categorize, ai_models(:qwen), ai_models(:gpt_mini))

    assert_redirected_to settings_ai_routes_url(anchor: "categorize")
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

  test "copy chat route copies chat's capable models in order, without agents or entry settings" do
    AiRoute.where(feature: "chat").delete_all
    AiRoute.create!(feature: "chat", position: 0, ai_model: ai_models(:qwen), json_mode: "none")
    AiRoute.create!(feature: "chat", position: 1, ai_model: ai_models(:openclaw))
    AiRoute.create!(feature: "chat", position: 2, ai_model: ai_models(:gpt_mini))

    post copy_chat_settings_ai_route_url(:bill_setup)

    assert_equal %w[qwen3-8b gpt-4.1-mini], names_for(:bill_setup)
    assert_nil AiRoute.find_by(feature: "bill_setup", position: 0).json_mode
    assert_includes flash[:notice], "openclaw/main"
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
    def post_list(feature, *models)
      patch settings_ai_route_url(feature), params: { entries: models.each_with_index.to_h { |model, index| [ index.to_s, { ai_model_id: model.id } ] } }
    end

    def names_for(feature) = AiRoute.where(feature:).order(:position).map { _1.ai_model.name }
end
