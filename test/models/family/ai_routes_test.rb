require "test_helper"

# A household's models: the server's until it chooses its own, its own list once it has, and none when
# its last one is gone. The key per entry follows the household's keys.
class Family::AiRoutesTest < ActiveSupport::TestCase
  include AiTestHelper

  setup do
    @family = families(:dylan_family)
    @openai = ai_endpoints(:openai)
  end

  test "a feature the household hasn't customised uses the instance route and its keys" do
    assert_equal [ "openai/gpt-4.1-mini/test-key" ], described(:categorize)
  end

  test "a customised route runs the household's list in its order" do
    own = own_model("gpt-5-nano", capabilities: %w[structured_output])
    customise(:categorize, own, ai_models(:qwen))

    assert_equal [ "openai/gpt-5-nano/family-key", "gpu/qwen3-8b/test-key" ], described(:categorize)
  end

  test "an operator model runs on the household's key where it has one, and the server's elsewhere" do
    key!
    customise(:categorize, ai_models(:gpt_mini), ai_models(:qwen))

    assert_equal [ "openai/gpt-4.1-mini/family-key", "gpu/qwen3-8b/test-key" ], described(:categorize)
    assert_equal [ "openai/gpt-4.1-mini/family-key" ], described(:bill_setup), "the instance route takes the household's key too"
  end

  test "a route of the household's own models never reaches the server's key or a local server" do
    customise(:categorize, own_model("a", capabilities: %w[structured_output]), own_model("b", capabilities: %w[structured_output]))

    routes = Ai.plan(:categorize, family: @family, user: users(:family_admin).tap { _1.update!(ai_enabled: true) }).routes
    assert_equal [ "family-key" ], routes.map { _1.endpoint.api_key }.uniq
    assert routes.none? { _1.endpoint.local? }
  end

  test "an endpoint the operator makes local stops getting the household's key and its own models" do
    key!
    own = own_model("gpt-5-nano", capabilities: %w[structured_output])
    customise(:categorize, ai_models(:gpt_mini), own)
    @openai.update!(location: "local", base_url: "http://openai.local/v1")

    assert_equal [ "openai/gpt-4.1-mini/test-key" ], described(:categorize)
  end

  test "a route turned off has no models, so the feature isn't configured" do
    @family.ai_family_routes.create!(feature: "bill_setup", off: true)

    assert_empty @family.ai_routes_for(:bill_setup)
    assert_equal :not_configured, Ai.availability(:bill_setup, family: @family).reason
  end

  test "embedding keeps the instance's one model, on the household's key when it holds one there" do
    cloud_embed!
    @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:embed), api_key: "family-key")

    assert_equal [ "embed/nomic-embed-text/family-key" ], described(:embed)
    assert_equal [ "embed/nomic-embed-text/test-key" ], described(:embed, family: families(:empty)), "another household keeps the server's key"
    assert_not AiFamilyRoute.new(family: @family, feature: "embed").valid?
    assert_equal Ai::Embeddings.identity(families(:empty)), Ai::Embeddings.identity(@family),
                 "an embedding model's vectors compare whatever key made them"
  end

  test "on a vector store endpoint, a household's own key is a store of its own" do
    Ai::Config::Endpoint.any_instance.stubs(:vector_store?).returns(true)
    cloud_embed!
    operator = Ai::Embeddings.identity(@family)
    @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:embed), api_key: "family-key")

    assert_match(/\+\h{12}\z/, Ai::Embeddings.identity(@family))
    assert_not_equal operator, Ai::Embeddings.identity(@family)
  end

  test "the shadow route is the operator's, on the server's keys" do
    key!

    assert_equal [ "jev/jev-latest/test-key" ], described(:shadow_categorize)
  end

  test "an agent in the instance chat route keeps the agent's own key" do
    @family.ai_endpoint_credentials.new(ai_endpoint: ai_endpoints(:agent), api_key: "family-key").save!(validate: false)

    assert_includes described(:chat), "agent/openclaw/main/test-key"
  end

  test "external chat keeps the instance agent on a customised chat route, but not on one turned off" do
    customise(:chat, ai_models(:gpt_mini))
    @family.update!(assistant_type: "external")
    user = users(:family_admin).tap { _1.update!(ai_enabled: true) }

    assert Ai.available?(:chat, family: @family, user:)
    assert_equal [ "agent" ], Ai.plan(:chat, family: @family, user:).routes.map { _1.endpoint.name }

    @family.ai_family_routes.find_by!(feature: "chat").update!(off: true)
    assert_equal :not_configured, Ai.availability(:chat, family: @family, user:).reason
  end

  test "a first list starts from the household's use of chat's models, not only the server's" do
    Setting.ai_own_model_features = %w[categorize]
    Ai::ConfigEdit.call { AiRoute.where(feature: "categorize").update_all(ai_model_id: ai_models(:jev_latest).id) }
    Ai::Config.expire
    AiFamilyRoute.follow_chat!(@family, :categorize)

    AiFamilyRoute.start_list!(@family, :categorize)

    assert_equal [ "openai/gpt-4.1-mini/test-key" ], described(:categorize)
  end

  test "another household's key and route are never used" do
    other = families(:empty)
    other.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "other-key")
    route = other.ai_family_routes.create!(feature: "categorize")
    route.entries.create!(position: 0, ai_model: ai_models(:qwen))

    assert_equal [ "openai/gpt-4.1-mini/test-key" ], described(:categorize)
  end

  test "a route entry takes a model that can do the feature, and one model only" do
    route = @family.ai_family_routes.create!(feature: "chat")

    assert_not route.entries.build(position: 0, ai_model: ai_models(:nomic)).valid?
    assert_not route.entries.build(position: 0, ai_model: ai_models(:openclaw)).valid?
    assert_not route.entries.build(position: 0, ai_model: ai_models(:gpt_mini), ai_family_model: own_model("x", capabilities: %w[tools streaming])).valid?
    assert route.entries.build(position: 0, ai_model: ai_models(:gpt_mini)).valid?
  end

  test "keys go only on cloud endpoints that aren't agents" do
    assert_not @family.ai_endpoint_credentials.build(ai_endpoint: ai_endpoints(:gpu), api_key: "k").valid?
    assert_not @family.ai_endpoint_credentials.build(ai_endpoint: ai_endpoints(:agent), api_key: "k").valid?
    assert @family.ai_endpoint_credentials.build(ai_endpoint: @openai, api_key: "k").valid?
  end

  test "removing a key removes the models that need it and their route entries" do
    own = own_model("gpt-5-nano", capabilities: %w[structured_output])
    customise(:categorize, own)

    @family.ai_endpoint_credentials.sole.destroy!
    AiFamilyRoute.turn_off_empty!

    assert_not AiFamilyModel.exists?(own.id)
    assert @family.ai_family_routes.find_by!(feature: "categorize").off?, "a list left empty stops the feature"
    assert_empty @family.ai_routes_for(:categorize)
  end

  private
    # Households hold keys only on cloud endpoints.
    def cloud_embed! = ai_endpoints(:embed).update!(location: "cloud", base_url: "https://embed.example.test/v1")

    def key! = @family.ai_endpoint_credentials.find_or_create_by!(ai_endpoint: @openai) { _1.api_key = "family-key" }

    def own_model(name, capabilities:)
      key!.ai_family_models.create!(name:, capabilities:)
    end

    def customise(feature, *models)
      route = @family.ai_family_routes.create!(feature: feature.to_s)
      models.each_with_index do |model, position|
        route.entries.create!(position:, ai_model: (model if model.is_a?(AiModel)), ai_family_model: (model if model.is_a?(AiFamilyModel)))
      end
    end

    def described(feature, family: @family) = family.ai_routes_for(feature).map { "#{_1.endpoint.name}/#{_1.model.name}/#{_1.endpoint.api_key}" }
end
