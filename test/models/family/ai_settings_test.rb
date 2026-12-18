require "test_helper"

class Family::AiSettingsTest < ActiveSupport::TestCase
  setup { @family = families(:dylan_family) }

  test "chat mode is external only for an external assistant type" do
    @family.update!(assistant_type: "external")
    assert @family.chat_mode_external?

    @family.update!(assistant_type: "builtin")
    assert_not @family.chat_mode_external?
  end

  test "the settings' constants and validations are still Family's" do
    assert_equal %w[builtin external], Family::ASSISTANT_TYPES

    @family.categorization_confidence_threshold = 2
    assert_not @family.valid?
    assert @family.errors.key?(:categorization_confidence_threshold)
  end

  test "a household's key never goes to a server that was local when the configuration was read" do
    @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "family-key")
    keys = lambda do |location|
      model = ai_model(endpoint: ai_endpoint(name: "openai", location:, api_key: "server-key"))
      config = Ai::Config.new(endpoints: [ model.endpoint ], models: [ model ], routes: { categorize: [ Ai::Route.new(feature: :categorize, model:) ] })
      @family.ai_routes_for(:categorize, config:).map { _1.endpoint.api_key }
    end

    assert_equal %w[server-key], keys.(:local)
    assert_equal %w[family-key], keys.(:cloud)
  end
end
