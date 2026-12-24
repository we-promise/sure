require "test_helper"

class Settings::Ai::FamilyRoutesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @family = families(:dylan_family)
    sign_in users(:family_admin)
    Setting.ai_own_model_features = %w[categorize]
    Ai::Config.expire
  end

  test "each feature shows the server's models until the household chooses its own, and can go back" do
    get settings_ai_features_url
    assert_select "#chat ol li", text: /gpt-4.1-mini.*openai/m
    assert_select "#chat form[action=?]", customise_settings_ai_family_route_path(:chat)
    assert_select "#bill_setup ol", count: 0
    assert_select "#bill_setup input[role=switch][checked]"

    post customise_settings_ai_family_route_url(:chat)
    assert_redirected_to settings_ai_features_url(anchor: "chat")
    assert_equal %w[gpt-4.1-mini], names(:chat), "without the server's agents"
    get settings_ai_features_url
    assert_includes css_select("#chat").text, I18n.t("settings.ai.family_routes.models.our_models")

    delete settings_ai_family_route_url(:chat)
    assert_not @family.ai_family_routes.exists?(feature: "chat")
  end

  test "a save replaces the list in order, for merchants and finding their websites alike" do
    save_list(:detect_merchants, ai_models(:qwen), ai_models(:gpt_mini))

    assert_equal %w[qwen3-8b gpt-4.1-mini], names(:detect_merchants)
    assert_equal %w[qwen3-8b gpt-4.1-mini], names(:enhance_merchants)
  end

  test "removing the last model stops the feature, and offers both ways on" do
    save_list(:categorize)

    assert @family.ai_family_routes.find_by!(feature: "categorize").off?
    assert_empty @family.ai_routes_for(:categorize)
    get settings_ai_features_url
    assert_includes css_select("#categorize").text, I18n.t("settings.ai.family_routes.models.no_model_left")
    assert_includes css_select("#categorize").text, I18n.t("settings.ai.family_routes.models.use_server")

    save_list(:categorize, ai_models(:qwen))
    assert_equal %w[qwen3-8b], @family.ai_routes_for(:categorize).map { _1.model.name }
  end

  test "a feature that uses chat's models uses the household's own, and its own list comes back" do
    save_list(:chat, ai_models(:qwen))
    save_list(:categorize, ai_models(:gpt_mini))

    patch follow_chat_settings_ai_family_route_url(:categorize), params: { follow_chat: "1" }
    assert_equal %w[qwen3-8b], @family.ai_routes_for(:categorize).map { _1.model.name }
    assert_equal %w[qwen3-8b], @family.ai_routes_for(:bill_setup).map { _1.model.name }, "one that follows by default"

    patch follow_chat_settings_ai_family_route_url(:categorize), params: { follow_chat: "0" }
    assert_equal %w[gpt-4.1-mini], @family.ai_routes_for(:categorize).map { _1.model.name }
  end

  test "a change to a feature's models, or to chat's, says at once who gets the data now" do
    @family.update!(ai_consents: { "categorize" => { "sends" => Ai::Routes.sends_for(:categorize) } })
    save_list(:chat, ai_models(:qwen))
    save_list(:categorize, ai_models(:gpt_mini))

    patch follow_chat_settings_ai_family_route_url(:categorize), params: { follow_chat: "1" }, as: :turbo_stream
    assert_match "Sent to gpu", about(:categorize)

    patch settings_ai_family_route_url(:chat), params: { entries: { "0" => { model: "model:#{ai_models(:gpt_mini).id}" } } }, as: :turbo_stream
    assert_match "Sent to openai", about(:categorize)
  end

  test "thinking is kept for each model when the list is reordered" do
    thinker = AiModel.create!(ai_endpoint: ai_endpoints(:gpu), name: "thinker", capabilities: %w[tools streaming structured_output thinking])
    save_list(:categorize, ai_models(:gpt_mini), thinker)

    patch thinking_settings_ai_family_route_url(:categorize), params: { model: "model:#{thinker.id}", reasoning_effort: "low" }
    save_list(:categorize, thinker, ai_models(:gpt_mini))

    assert_equal [ "low", nil ], @family.ai_routes_for(:categorize).map(&:reasoning_effort)
  end

  test "choosing our own starts with the server's thinking" do
    thinker = AiModel.create!(ai_endpoint: ai_endpoints(:gpu), name: "thinker", capabilities: %w[tools streaming structured_output thinking])
    Ai::ConfigEdit.call { AiRoute.replace_list!("categorize", [ { ai_model_id: thinker.id, reasoning_effort: "high" } ]) }

    post customise_settings_ai_family_route_url(:categorize)

    assert_equal [ "high" ], @family.ai_routes_for(:categorize).map(&:reasoning_effort)
  end

  test "a household can choose its own chat models on a server that has none" do
    AiRoute.where(feature: "chat").delete_all
    Ai::Config.expire

    get settings_ai_features_url

    assert_select "#chat form[action=?]", customise_settings_ai_family_route_path(:chat)
  end

  test "a household's own list starts without the server's models that can't do the feature" do
    AiRoute.where(feature: "categorize").delete_all
    [ ai_models(:nomic), ai_models(:qwen) ].each_with_index do |ai_model, position|
      AiRoute.new(feature: "categorize", ai_model:, position:).save!(validate: false)
    end
    Ai::Config.expire

    post customise_settings_ai_family_route_url(:categorize)

    assert_equal %w[qwen3-8b], names(:categorize)
  end

  test "a list that lost its last model can be repaired while its feature is off" do
    save_list(:categorize)
    @family.withdraw_ai_consent!(:categorize)

    get settings_ai_features_url
    assert_includes css_select("#categorize").text, I18n.t("settings.ai.family_routes.models.no_model_left")

    save_list(:categorize, ai_models(:qwen))
    assert_not @family.reload.ai_consented?(:categorize)
    get settings_ai_features_url
    assert_select "#categorize input[role=switch]"
  end

  test "another household's models can't be listed, and document search can't be customised" do
    other = families(:empty).ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "o").ai_family_models.create!(name: "theirs", capabilities: %w[structured_output])

    patch settings_ai_family_route_url(:categorize), params: { entries: { "0" => { model: "own:#{other.id}" } } }
    assert flash[:alert].present?
    assert_not @family.ai_family_routes.exists?(feature: "categorize")

    save_list(:embed, ai_models(:nomic))
    assert_response :not_found
  end

  test "a model the household adds that the server has on the same provider is offered once, as the household's" do
    own = own_twin!
    save_list(:categorize, ai_models(:qwen))

    assert_equal [ "own:#{own.id}" ], offered("gpt-4.1-mini")
  end

  test "the server's copy is offered for what the household's can't do" do
    own_twin!(capabilities: %w[vision])
    save_list(:categorize, ai_models(:qwen))

    assert_equal [ "model:#{ai_models(:gpt_mini).id}" ], offered("gpt-4.1-mini")
  end

  test "a listed model isn't offered again from either copy, and a list holding both can still be changed" do
    own = own_twin!
    server = "model:#{ai_models(:gpt_mini).id}"

    [ [ server ], [ "own:#{own.id}" ], [ server, "own:#{own.id}" ] ].each do |tokens|
      save_tokens(:categorize, *tokens)
      assert_empty offered("gpt-4.1-mini"), tokens.inspect
    end
    assert_select "#categorize ol > li", count: 2

    save_tokens(:categorize, "own:#{own.id}", server)
    assert_equal [ own, ai_models(:gpt_mini) ], listed_models(:categorize)
    save_tokens(:categorize, server)
    assert_equal [ ai_models(:gpt_mini) ], listed_models(:categorize)
  end

  test "with one household the rows change the server's models, until another joins" do
    users(:family_admin).update!(role: :super_admin)
    Family.any_instance.stubs(:only_household?).returns(true)
    get settings_ai_features_url
    assert_select "#categorize form[action=?]", settings_ai_route_path(:categorize)
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.features.overview.only_household"))
    before = Ai::Routes::PAGE_FEATURES.index_with { |feature| @family.ai_routes_for(feature) }

    Family.any_instance.stubs(:only_household?).returns(false)
    get settings_ai_features_url
    assert_select "#categorize form[action=?]", customise_settings_ai_family_route_path(:categorize)
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.features.overview.shared"))
    assert_equal before, Ai::Routes::PAGE_FEATURES.index_with { |feature| @family.ai_routes_for(feature) }, "what it runs hasn't changed"
  end

  test "under a config file a household still chooses its own" do
    users(:family_admin).update!(role: :super_admin)
    Family.any_instance.stubs(:only_household?).returns(true)
    Setting.ai_config_source = "config_file"
    Ai::Config.expire

    get settings_ai_features_url
    assert_select "#categorize form[action=?]", customise_settings_ai_family_route_path(:categorize)
  ensure
    Setting.ai_config_source = "ui"
  end

  test "a change redraws only its own row, and chat's redraws every feature that may follow it" do
    save_list(:categorize, ai_models(:qwen), headers: { "Accept" => "text/vnd.turbo-stream.html" })
    assert_equal %w[about_categorize models_categorize], css_select("turbo-stream").pluck("target")

    save_list(:chat, ai_models(:qwen), headers: { "Accept" => "text/vnd.turbo-stream.html" })
    assert_equal Ai::Routes::PAGE_FEATURES.flat_map { [ "about_#{_1}", "models_#{_1}" ] }, css_select("turbo-stream").pluck("target")
  end

  private
    def about(feature) = Nokogiri::HTML(css_select("turbo-stream[target='about_#{feature}'] template").first.inner_html).text.squish

    def save_list(feature, *models, **options)
      entries = models.each_with_index.to_h { |model, index| [ index.to_s, { model: "model:#{model.id}" } ] }
      patch settings_ai_family_route_url(feature), params: { entries: }, **options
    end

    def save_tokens(feature, *tokens)
      patch settings_ai_family_route_url(feature), params: { entries: tokens.each_with_index.to_h { |model, index| [ index.to_s, { model: } ] } }
    end

    def own_twin!(capabilities: %w[structured_output])
      @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "ours").ai_family_models.create!(name: "gpt-4.1-mini", capabilities:)
    end

    # The tokens of the models called `name` in Categories' "Add a model" menu.
    def offered(name)
      get settings_ai_features_url
      css_select("#categorize form").select { _1.text.squish.start_with?("#{name} · ") }
                                    .map { |form| form.css("input[name$='[model]']").last["value"] }
    end

    def listed_models(feature) = @family.ai_family_routes.find_by!(feature: feature.to_s).entries.map(&:model)

    def names(feature) = @family.ai_family_routes.find_by!(feature: feature.to_s).entries.map { _1.model.name }
end
