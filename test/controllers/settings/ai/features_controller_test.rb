require "test_helper"

class Settings::Ai::FeaturesControllerTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper
  include ActiveJob::TestHelper

  STREAM = { "Accept" => "text/vnd.turbo-stream.html" }.freeze

  setup do
    @user = users(:family_admin)
    sign_in @user
    @family = @user.family
  end

  test "each feature that's off says what it sends, and to every provider that may get it, before it's turned on" do
    @family.update!(ai_consents: {})
    @family.rules.destroy_all

    get settings_ai_features_url

    assert_equal Ai::Routes::PAGE_FEATURES.map(&:to_s), css_select("section[aria-labelledby$=_heading]").pluck("id")
    text = css_select("#categorize").text
    assert_includes text, "Sends transaction names, notes"
    endpoints = @family.ai_routes_for(:categorize).map(&:endpoint).uniq
    endpoints.each { |endpoint| assert_includes text, I18n.t("settings.ai.places.#{endpoint.location}", name: endpoint.name) }
    assert_includes text, I18n.t("settings.ai.features.row.adds_rule")
    assert_not_includes css_select("#bill_setup").text, I18n.t("settings.ai.features.row.adds_rule")
    assert_select "#models_categorize", count: 0
    assert_select "[data-turbo-confirm]", count: 0
  end

  # A sentence in settings.ai.features.sends names what the routing table says a row sends. When this
  # fails, update the sentence with it.
  test "each sentence covers what its feature sends" do
    assert_equal({ chat: %i[chat_messages looked_up_financial_data stored_document_text],
                   categorize: %i[transaction_names transaction_notes transaction_amounts transaction_types merchant_names category_names],
                   detect_merchants: %i[transaction_names transaction_notes transaction_amounts transaction_types merchant_names],
                   bill_setup: %i[transaction_dates transaction_amounts transaction_names category_names bill_configuration],
                   extract_pdf: %i[uploaded_document] },
                 Ai::Routes::PAGE_FEATURES.index_with { Ai::Routes.sends_for(_1) })
  end

  test "turning Categories on records what it sends, adds its rule last and emails the other members" do
    @family.update!(ai_consents: {})
    @family.ai_rules(:categorize).destroy_all

    assert_enqueued_emails @family.users.where(active: true).count - 1 do
      patch settings_ai_features_url, params: { key: "categorize", on: "1" }, headers: STREAM
    end

    assert_equal %w[ai_overview categorize], css_select("turbo-stream[action=replace]").pluck("target")
    assert_includes flash.now[:notice].to_s + response.body, I18n.t("settings.ai.features.update.rule_added.one")
    entry = @family.reload.ai_consents["categorize"]
    assert_equal Ai::Routes.sends_for(:categorize).map(&:to_s), entry["sends"]
    assert_equal @user.id, entry["by"]
    rule = @family.ai_rules(:categorize).sole
    assert rule.active?
    assert_equal @family.rules.ordered.last, rule
    assert Ai.available?(:categorize, family: @family)
  end

  test "one member's email that can't be queued doesn't cost the others theirs" do
    @family.update!(ai_consents: {})
    others = @family.users.where(active: true).where.not(id: @user.id).count
    mail = stub("mail")
    mail.expects(:deliver_later).times(others).raises(RedisClient::CannotConnectError, "down").then.returns(true)
    AiConsentMailer.any_instance.stubs(:background_turned_on)
    AiConsentMailer.stubs(:with).returns(stub(background_turned_on: mail))

    patch settings_ai_features_url, params: { key: "categorize", on: "1" }

    assert @family.reload.ai_consented?(:categorize)
    assert_equal 1, DebugLogEntry.where(source: "Family::AiSettings#notify_background_ai").count
  end

  test "a rule that's off or gone is said once, with the way to start it" do
    @family.ai_rules(:categorize).destroy_all
    get settings_ai_features_url
    assert_select "#categorize button", text: I18n.t("settings.ai.features.row.missing_rule")

    post rule_settings_ai_features_url, params: { key: "categorize" }
    rule = @family.ai_rules(:categorize).sole
    rule.update!(active: false)

    get settings_ai_features_url
    assert_select "#categorize button", text: I18n.t("settings.ai.features.row.inactive_rule")

    post rule_settings_ai_features_url, params: { key: "categorize" }
    assert rule.reload.active?
    get settings_ai_features_url
    assert_not_includes css_select("#categorize").text, I18n.t("settings.ai.features.row.no_rule")

    post rule_settings_ai_features_url, params: { key: "chat" }
    assert_response :not_found
  end

  test "turning Categories on turns its rule back on, as the classifier's switch does, and adds no second one" do
    @family.update!(ai_consents: {})
    @family.ai_rules(:categorize).destroy_all
    @family.start_ai_rule!(:categorize)
    rule = @family.ai_rules(:categorize).sole
    rule.update!(active: false)

    patch settings_ai_features_url, params: { key: "categorize", on: "1" }

    assert_equal rule, @family.ai_rules(:categorize).sole
    assert rule.reload.active?
    assert_not_includes flash[:notice], I18n.t("settings.ai.features.update.rule_added.one")
  end

  test "turning a feature people start themselves on emails no one, and off leaves the others and the rules" do
    @family.update!(ai_consents: {})
    assert_no_enqueued_emails { patch settings_ai_features_url, params: { key: "chat", on: "1" } }
    assert_redirected_to settings_ai_features_url(anchor: "chat")
    patch settings_ai_features_url, params: { key: "categorize", on: "1" }

    assert_no_difference "@family.rules.count" do
      patch settings_ai_features_url, params: { key: "categorize", on: "0" }
    end
    assert_equal %w[chat], @family.reload.ai_consents.keys
  end

  test "turn on all covers what can run, and is offered while everything is off" do
    get settings_ai_features_url
    assert_select "button", text: I18n.t("settings.ai.features.overview.turn_on_all"), count: 0

    @family.update!(ai_consents: {})
    AiRoute.where(feature: "bill_setup").delete_all
    Setting.ai_own_model_features = %w[bill_setup]
    Ai::Config.expire
    get settings_ai_features_url
    assert_select "button", text: I18n.t("settings.ai.features.overview.turn_on_all")
    assert_select "#ai_bill_setup", count: 0

    patch settings_ai_features_url, params: { all: "1" }
    assert_equal %w[categorize chat detect_merchants extract_pdf], @family.reload.ai_consents.keys.sort
    assert_equal %i[active active], %i[categorize detect_merchants].map { @family.ai_rule_state(_1) }
  end

  test "turn on all from a page left open changes nothing when nothing is left to turn on" do
    assert_no_changes(-> { @family.reload.ai_consents }) do
      assert_no_enqueued_emails { patch settings_ai_features_url, params: { all: "1" } }
    end
    assert_redirected_to settings_ai_features_url

    @family.update!(ai_consents: {})
    AiRoute.delete_all
    Ai::Config.expire
    patch settings_ai_features_url, params: { all: "1" }
    assert_redirected_to settings_ai_features_url
    assert_empty @family.reload.ai_consents
  end

  test "with no model the page is the steps to set AI up, and whoever can't add one is told who can" do
    @family.update!(ai_consents: {})
    AiRoute.delete_all
    Ai::Config.expire

    get settings_ai_features_url
    assert_select "#ai_overview", text: /#{Regexp.escape(I18n.t("settings.ai.features.overview.add_model"))}/
    assert_includes css_select("#ai_overview").text, I18n.t("settings.ai.ask_manager")
    assert_select "#ai_overview input[role=switch]", count: 1
    assert_select "section[aria-labelledby$=_heading] input[role=switch]", count: 0

    @user.update!(role: :super_admin)
    get settings_ai_features_url
    assert_select "#ai_overview a[href=?]", new_settings_ai_endpoint_path(return_to: "features")
  end

  test "a feature whose models are gone can still be turned off" do
    AiRoute.delete_all
    Ai::Config.expire

    get settings_ai_features_url
    assert_select "#ai_categorize[checked]"
    patch settings_ai_features_url, params: { key: "categorize", on: "0" }
    assert_not @family.reload.ai_consented?(:categorize)
  end

  test "a feature that would send more is paused until it's allowed, and a new provider doesn't pause it" do
    @family.update!(ai_consents: @family.ai_consents.merge("bill_setup" => { "sends" => %w[transaction_dates], "at" => Time.current.iso8601, "by" => nil }))

    get settings_ai_features_url
    assert_select "#ai_bill_setup[checked]"
    assert_includes css_select("#bill_setup").text, I18n.t("ai.sends.bill_configuration")
    assert_select "#bill_setup button", text: I18n.t("settings.ai.features.row.allow")

    patch settings_ai_features_url, params: { key: "bill_setup", on: "1" }
    assert @family.reload.ai_consent_current?(:bill_setup)

    Ai::ConfigEdit.call { AiRoute.replace_list!("chat", [ { ai_model_id: ai_models(:qwen).id } ]) }
    get settings_ai_features_url
    assert_not_includes css_select("#bill_setup").text, I18n.t("settings.ai.features.row.allow")
  end

  test "an unknown row is refused" do
    patch settings_ai_features_url, params: { key: "search_documents", on: "1" }

    assert_equal I18n.t("settings.ai.features.update.invalid"), flash[:alert]
  end

  test "an agent can answer chats only when the server lists one" do
    get settings_ai_features_url
    assert_select "#chat label", text: "Let agent answer chats"
    patch settings_ai_features_url, params: { family: { agent_chat: "1" } }
    assert_equal "external", @family.reload.assistant_type
    get settings_ai_features_url
    assert_includes css_select("#chat").text, I18n.t("settings.ai.features.row.sent_to", names: "agent")

    AiRoute.where(feature: "chat", ai_model: ai_models(:openclaw)).destroy_all
    get settings_ai_features_url
    assert_includes css_select("#chat").text, I18n.t("settings.ai.features.chat_settings.agent_gone")
    assert_not_includes css_select("#chat").text, I18n.t("settings.ai.features.row.sent_to", names: "").strip
    patch settings_ai_features_url, params: { family: { agent_chat: "0" } }
    get settings_ai_features_url
    assert_select "#family_agent_chat", count: 0
    patch settings_ai_features_url, params: { family: { agent_chat: "1" } }
    assert_equal "builtin", @family.reload.assistant_type
  end

  test "built-in chat on a server that has only an agent says it can't answer" do
    AiRoute.where.not(ai_model: ai_models(:openclaw)).delete_all
    Ai::Config.expire
    @family.update!(assistant_type: "builtin")

    get settings_ai_features_url

    assert_includes css_select("#chat").text, "Chat is unavailable"
  end

  test "on a server with only an agent, turning chat on lets it answer" do
    @family.update!(ai_consents: {})
    AiRoute.where.not(ai_model: ai_models(:openclaw)).delete_all
    Ai::Config.expire

    patch settings_ai_features_url, params: { key: "chat", on: "1" }

    assert_equal "external", @family.reload.assistant_type
    assert Ai.available?(:chat, family: @family, user: @user)
  end

  test "every page where AI is turned on or set up says Langfuse may log prompts and replies" do
    langfuse = { LANGFUSE_PUBLIC_KEY: "pk", LANGFUSE_SECRET_KEY: "sk", LANGFUSE_HOST: "https://langfuse.example.test" }
    notice = "may also be logged in Langfuse at langfuse.example.test"

    with_env_overrides(langfuse) do
      [ settings_ai_features_url, settings_ai_documents_url, settings_preferences_url, tools_onboarding_url ].each do |url|
        get url
        assert_includes css_select("body").text, notice, url
      end
      sign_in users(:sure_support_staff)
      get settings_ai_server_url
      assert_includes css_select("body").text, notice
    end
  end

  test "turning on a feature another admin just turned on emails nobody again" do
    @family.update!(ai_consents: {})
    patch settings_ai_features_url, params: { key: "categorize", on: "1" }
    agreed = @family.reload.ai_consents["categorize"]

    travel 1.minute
    assert_no_enqueued_emails { patch settings_ai_features_url, params: { key: "categorize", on: "1" } }
    assert_equal agreed, @family.reload.ai_consents["categorize"]
  end

  test "a feature isn't called working when its model failed a check the feature needs" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    model = Ai::Config.current.routes_for(:chat).first.model
    passing = Ai::Health::Result.new(status: :passing)
    working = I18n.t("settings.ai.health.working")

    Ai::Health::Report.store(model, results: { chat: passing, tools: passing })
    get settings_ai_features_url
    assert_includes css_select("#about_chat").text, working

    Ai::Health::Report.store(model, results: { chat: passing, tools: Ai::Health::Result.new(status: :failing, failure_code: :no_tool_call) })
    get settings_ai_features_url
    assert_not_includes css_select("#about_chat").text, working
  end

  test "a feature isn't called working while its checked model is skipped" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    route = Ai::Config.current.routes_for(:chat).first
    Ai::Health::Report.store(route.model, results: { chat: Ai::Health::Result.new(status: :passing) })
    Ai::DownMarks.mark(route, Ai::Error::Unreachable.new("refused"))

    get settings_ai_features_url

    assert_not_includes css_select("#about_chat").text, I18n.t("settings.ai.health.working")
  end

  test "the month's total is unknown, not zero, when no call had a price" do
    @family.llm_usages.delete_all
    @family.llm_usages.create!(provider: "gpu", model: "qwen3-8b", operation: "categorize", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2)

    get settings_ai_features_url

    assert_includes css_select("#ai_overview").text, I18n.t("settings.ai.usage.no_price")
    assert_not_includes css_select("#ai_overview").text, "$0.00"
  end

  test "RubyLLM's metrics carry no prompts, so no page mentions them" do
    with_env_overrides(LANGFUSE_PUBLIC_KEY: nil, LANGFUSE_SECRET_KEY: nil, OTLP_ENDPOINT: "https://metrics.example.test") do
      get settings_ai_features_url
      assert_no_match(/logged|metrics\.example/, css_select("main").text)
    end
  end

  test "a member can't change it" do
    sign_in users(:family_member)

    patch settings_ai_features_url, params: { key: "chat", on: "0" }
    assert_redirected_to accounts_url
    post rule_settings_ai_features_url, params: { key: "categorize" }
    assert_redirected_to accounts_url
    assert @family.reload.ai_consented?(:chat)
  end

  test "the threshold shows only when a calibrated model categorizes, and is saved between 0 and 1" do
    preview(true)
    get settings_ai_features_url
    assert_select "input[name='family[categorization_confidence_threshold]']", count: 0
    AiRoute.find_by!(feature: "categorize").update!(ai_model: ai_models(:jev_latest))
    Setting.ai_own_model_features = %w[categorize]
    Ai::Config.expire
    get settings_ai_features_url
    assert_select "#categorize input[name='family[categorization_confidence_threshold]']"

    patch settings_ai_features_url, params: { family: { categorization_confidence_threshold: "0.6" } }
    assert_redirected_to settings_ai_features_url(anchor: "categorize")
    assert_equal 0.6, @family.reload.categorization_confidence_threshold.to_f

    patch settings_ai_features_url, params: { family: { categorization_confidence_threshold: "2" } }
    assert_equal I18n.t("settings.ai.features.update.invalid"), flash[:alert]
    assert_equal 0.6, @family.reload.categorization_confidence_threshold.to_f
  end

  test "comparisons with a second model are the household's own switch under Categories" do
    @family.withdraw_ai_consent!(:shadow_categorize)
    families(:empty).withdraw_ai_consent!(:shadow_categorize)
    get settings_ai_features_url
    assert_select "#categorize #ai_shadow_categorize:not([checked])"
    place = Ai::Config.current.routes_for(:shadow_categorize).first.endpoint
    text = css_select("#shadow_categorize").text
    assert_includes text, I18n.t("settings.ai.places.#{place.location}", name: place.name)
    assert_includes text, I18n.t("settings.ai.features.comparison.no_rate")

    assert_enqueued_emails(@family.users.where(active: true).count - 1) do
      patch settings_ai_features_url, params: { key: "shadow_categorize", on: "1" }
    end
    assert_redirected_to settings_ai_features_url(anchor: "categorize")
    assert @family.reload.ai_consented?(:shadow_categorize)
    assert_not families(:empty).reload.ai_consented?(:shadow_categorize), "another household is untouched"

    patch settings_ai_features_url, params: { key: "shadow_categorize", on: "0" }
    assert_not @family.reload.ai_consented?(:shadow_categorize)
    assert @family.ai_consented?(:categorize), "Categories stays on"
  end

  test "the comparison isn't shown without a second model, nor while Categories is off" do
    @family.withdraw_ai_consent!(:shadow_categorize)
    AiRoute.where(feature: "shadow_categorize").delete_all
    Ai::Config.expire
    get settings_ai_features_url
    assert_select "#shadow_categorize", count: 0

    use_ai_routes
    @family.withdraw_ai_consent!(:categorize)
    get settings_ai_features_url
    assert_select "#shadow_categorize", count: 0
  end

  test "with one household, the second model is chosen under the switch" do
    @user.update!(role: :super_admin)
    Family.any_instance.stubs(:only_household?).returns(true)
    @family.consent_ai!(:shadow_categorize, by: @user)

    get settings_ai_features_url
    assert_select "#shadow_categorize form[action=?]", settings_ai_route_path(:shadow_categorize)
  end

  test "without preview features the threshold is neither shown nor saved" do
    preview(false)

    get settings_ai_features_url
    assert_select "input[name^='family[categorization_']", count: 0
    patch settings_ai_features_url, params: { family: { categorization_confidence_threshold: "0.5" } }
    assert_not_equal 0.5, @family.reload.categorization_confidence_threshold.to_f
  end

  private
    def preview(on) = @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => on))
end
