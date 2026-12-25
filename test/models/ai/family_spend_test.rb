require "test_helper"

# The two household limits beside the endpoint's: the operator's limit for a household covers its
# calls on the operator's keys, and the household's own limit its calls on its own keys.
class Ai::FamilySpendTest < ActiveSupport::TestCase
  include AiTestHelper

  ai_capsule!

  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
    travel_to Time.utc(2026, 12, 12, 10)
    @openai = ai_endpoints(:openai)
    @openai.ai_models.create!(name: "free-model", capabilities: %w[structured_output], input_cost_per_mtok: 0, output_cost_per_mtok: 0)
    ai_models(:gpt_mini).update!(input_cost_per_mtok: 1, output_cost_per_mtok: 2)
  end

  test "spend splits into the household's operator-key and own-key totals, and the endpoint total spans households" do
    spent(3, family_key: false)
    spent(5, family_key: true)
    spent(7, family_key: false, family: families(:empty))

    assert_equal({ operator: 3.0, own: 5.0 }, Ai::Spend.for_family(@family))
    assert_equal({ "openai" => 10.0 }, Ai::Spend.by_endpoint([ "openai" ]))
    assert_equal 3.0, Ai::Spend.by_family[@family.id]
  end

  test "the operator's limit for a household stops its paid models on the operator's keys and keeps free ones" do
    @family.update!(ai_operator_cost_cap: 5)
    spent(5, family_key: false)
    customise(:bill_setup, ai_models(:gpt_mini), AiModel.find_by!(name: "free-model"))

    assert_equal %w[free-model], plan_names(:bill_setup)
  end

  test "the operator's limit doesn't cover the household's own key" do
    @family.update!(ai_operator_cost_cap: 5)
    spent(5, family_key: false)
    own = key!.ai_family_models.create!(name: "own-model", capabilities: %w[structured_output], input_cost_per_mtok: 1, output_cost_per_mtok: 1)
    customise(:bill_setup, own)

    assert_equal %w[own-model], plan_names(:bill_setup)
  end

  test "the household's own limit stops its paid models on its own key, and a model with no price, but not the server's free one" do
    @family.update!(ai_own_cost_cap: 20)
    spent(20, family_key: true)
    unpriced = key!.ai_family_models.create!(name: "own-unpriced", capabilities: %w[structured_output])
    customise(:bill_setup, unpriced, ai_models(:qwen))

    assert_equal %w[qwen3-8b], plan_names(:bill_setup)
  end

  test "a household's model costs what the household set, counts toward its own limit, and leaves the server's price alone" do
    @openai.update!(responses_api: false, base_url: "https://llm.example.test/v1")
    @family.update!(ai_own_cost_cap: 1)
    own = key!.ai_family_models.create!(name: "gpt-4.1-mini", capabilities: %w[structured_output], input_cost_per_mtok: 1_000, output_cost_per_mtok: 1_000)
    customise(:bill_setup, own)
    stub_request(:post, "https://llm.example.test/v1/chat/completions").to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {
      id: "c1", model: "gpt-4.1-mini", choices: [ { index: 0, message: { role: "assistant", content: '{"ok":true}' }, finish_reason: "stop" } ],
      usage: { prompt_tokens: 900, completion_tokens: 200, total_tokens: 1_100 }
    }.to_json)

    generate(Ai.plan(:bill_setup, family: @family, user: @user).routes.sole.model)
    generate(Ai::Config.current.model("openai", "gpt-4.1-mini"))

    assert_equal [ [ false, 0.0013 ], [ true, 1.1 ] ], @family.llm_usages.where(operation: "bill_setup").map { [ _1.family_key, _1.estimated_cost.to_f ] }.sort_by(&:last)
    assert_equal :own, Ai.availability(:bill_setup, family: @family, user: @user).detail.kind
  end

  test "an operator model on the household's key counts against the own limit only" do
    @family.update!(ai_own_cost_cap: 1)
    spent(1, family_key: true)
    key!

    availability = Ai.availability(:bill_setup, family: @family, user: @user)
    assert_equal :cost_cap_reached, availability.reason
    assert_equal :own, availability.detail.kind
    assert_includes availability.message_for(@user), "your household's own limit ($1.00)"
  end

  test "a call with no household meets only the endpoint's limit" do
    @family.update!(ai_operator_cost_cap: 0)
    route = Ai::Config.current.routes_for(:bill_setup).first

    assert_nil Ai::Spend.new(endpoints: [ route.endpoint ]).stopping(route)
    assert Ai::Spend.new(endpoints: [ route.endpoint ], family: @family).stopping(route)
  end

  test "the Keys page's banner lists each limit reached once" do
    @family.update!(ai_operator_cost_cap: 1)
    spent(2, family_key: false)

    assert_equal [ :operator_family ], @family.ai_limits_reached.map(&:kind)
  end

  private
    def key! = @family.ai_endpoint_credentials.find_or_create_by!(ai_endpoint: @openai) { _1.api_key = "family-key" }

    def generate(model)
      schema = { type: "object", properties: { ok: { type: "boolean" } }, required: %w[ok], additionalProperties: false }
      Ai::Transport.for(model.endpoint).generate(Ai::Transport::Base::Request.new(
        feature: :bill_setup, model:, family: @family, instructions: "Say ok.", input: "ok?", schema:, schema_name: "ok"
      ))
    end

    def spent(amount, family_key:, family: @family)
      LlmUsage.create!(family:, family_key:, provider: "openai", model: "gpt-4.1-mini", operation: "bill_setup", prompt_tokens: 1,
                       completion_tokens: 1, total_tokens: 2, estimated_cost: amount)
    end

    def customise(feature, *models)
      route = @family.ai_family_routes.create!(feature: feature.to_s)
      models.each_with_index do |model, position|
        route.entries.create!(position:, ai_model: (model if model.is_a?(AiModel)), ai_family_model: (model if model.is_a?(AiFamilyModel)))
      end
    end

    def plan_names(feature) = Ai.plan(feature, family: @family, user: @user).routes.map { _1.model.name }
end
