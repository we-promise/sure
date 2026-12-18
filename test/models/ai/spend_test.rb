require "test_helper"

# The endpoint spending limit: at the limit only paid models stop, a model priced at $0 keeps
# running, and a model with no price stops, since its spend can't be counted.
class Ai::SpendTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
    travel_to Time.utc(2026, 12, 12, 10)
    @cloud = ai_endpoint(name: "cloud", monthly_cost_cap: 10)
    @local = ai_endpoint(name: "local", base_url: "http://gpu.local:8080/v1", location: :local)
    @paid = ai_model(name: "paid-model", endpoint: @cloud, capabilities: %w[structured_output], prices: { input: 1, output: 2 })
    @free = ai_model(name: "free-model", endpoint: @cloud, capabilities: %w[structured_output], prices: { input: 0, output: 0 })
    @unpriced = ai_model(name: "unpriced-model", endpoint: @cloud, capabilities: %w[structured_output])
    @spare = ai_model(name: "spare", endpoint: @local, capabilities: %w[structured_output])
  end

  test "under the limit every entry runs" do
    spent(9.99)
    route(%w[cloud/paid-model])

    assert_equal %w[paid-model], plan.routes.map { _1.model.name }
  end

  test "an endpoint over its limit drops its paid entries and keeps its $0 ones" do
    spent(10)
    route(%w[cloud/paid-model cloud/free-model local/spare])

    assert_equal %w[free-model spare], plan.routes.map { _1.model.name }
  end

  test "a model with no price stops at the limit" do
    spent(10)
    route(%w[cloud/unpriced-model cloud/free-model])

    assert_equal %w[free-model], plan.routes.map { _1.model.name }
  end

  test "when nothing is left the feature is paused, naming the endpoint, its limit and the reset day" do
    spent(12)
    route(%w[cloud/paid-model])

    availability = Ai.availability(:bill_setup, family: @family, user: @user)
    assert_equal :cost_cap_reached, availability.reason
    assert_equal [ :endpoint, "cloud", 10.0, 12.0, Date.new(2027, 1, 1) ], availability.detail.to_h.values_at(:kind, :name, :cap, :spent, :resets_on)

    super_admin = users(:sure_support_staff)
    assert_includes availability.message_for(super_admin), "the server's limit for cloud ($10.00)"
    assert_includes availability.message_for(@user.tap { _1.role = "member" }), I18n.l(Date.new(2027, 1, 1), format: :long)
  end

  test "the month is UTC's: last month's spend doesn't count" do
    spent(50, at: Time.utc(2026, 11, 30, 23, 59))
    spent(1)
    route(%w[cloud/paid-model])

    assert_equal 1.0, Ai::Spend.by_endpoint([ "cloud" ])["cloud"]
    assert plan
  end

  test "an endpoint with no limit costs no spend query" do
    route(%w[local/spare])

    assert_no_queries_matching(/llm_usages/) { plan }
  end

  test "an embedding model priced at $0 input is free" do
    embedder = ai_model(name: "embedder", endpoint: @cloud, capabilities: %w[embedding], prices: { input: 0 })

    assert_not Ai::Route.new(feature: :embed, model: embedder).paid?
    assert Ai::Route.new(feature: :embed, model: embedder.with(prices: {})).paid?
  end

  test "a model that also embeds, priced at $0 input with no output price, is paid on a generation route" do
    both = ai_model(name: "both", endpoint: @cloud, capabilities: %w[embedding structured_output], prices: { input: 0 })

    assert Ai::Route.new(feature: :bill_setup, model: both).paid?
    assert_not Ai::Route.new(feature: :bill_setup, model: both.with(prices: { input: 0, output: 0 })).paid?
  end

  test "a Mistral model has its provider's price on its route and its settings page" do
    endpoint = AiEndpoint.create!(name: "mistral", protocol: "compatible", preset: "mistral", base_url: "https://api.mistral.ai/v1", location: "cloud")
    listed = RubyLLM.models.find("mistral-large-latest", provider: :mistral)
    model = endpoint.ai_models.new(name: "mistral-large-latest", capabilities: %w[tools])

    assert_equal({ input: listed.price(:input), output: listed.price(:output) },
                 Ai::Route.new(feature: :chat, model: model.to_config(endpoint.to_config)).price)
    assert model.priced?
    assert_not endpoint.ai_models.new(name: "mistral-ocr-latest").priced?
  end

  private
    def spent(amount, at: Time.current)
      LlmUsage.create!(family: @family, provider: "cloud", model: "paid-model", operation: "bill_setup", prompt_tokens: 1,
                       completion_tokens: 1, total_tokens: 2, estimated_cost: amount, created_at: at)
    end

    def route(names)
      Ai::Config.override = AiTestHelper.build_ai_config([ @paid, @free, @unpriced, @spare ], { bill_setup: names })
    end

    def plan = Ai.plan(:bill_setup, family: @family, user: @user)

    def assert_no_queries_matching(pattern, &block)
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
      assert_empty queries.grep(pattern)
    end
end
