require "test_helper"

# The validations on ai_endpoints, ai_models and ai_routes (Ai::ConfigLoader turns them into
# errors naming the entry).
class AiConfigRecordsTest < ActiveSupport::TestCase
  test "a cloud endpoint needs https; a local one may use http" do
    cloud = AiEndpoint.new(name: "x", protocol: "compatible", location: "cloud", base_url: "http://api.example.test/v1")
    assert_not cloud.valid?
    assert cloud.errors.of_kind?(:base_url, :https_required)

    cloud.location = "local"
    assert cloud.valid?, cloud.errors.full_messages.to_sentence
  end

  test "a cloud URL needs a host, and a local endpoint needs a URL so it never falls back to a cloud API" do
    assert_not AiEndpoint.new(name: "x", protocol: "compatible", location: "cloud", base_url: "https:/v1").valid?
    assert AiEndpoint.new(name: "x", protocol: "compatible", location: "cloud").valid?

    local = AiEndpoint.new(name: "x", protocol: "jev", location: "local")
    assert_not local.valid?
    assert local.errors.of_kind?(:base_url, :blank)
  end

  test "an endpoint needs a known protocol and JSON mode" do
    assert_not AiEndpoint.new(name: "x", protocol: "smtp", location: "local").valid?
    assert_not AiEndpoint.new(name: "x", protocol: "compatible", location: "local", json_mode: "yaml").valid?
  end

  test "a model's capabilities and prices must be known and not negative" do
    model = ai_models(:qwen).dup
    model.name = "other"
    model.capabilities = %w[tools telepathy]
    model.input_cost_per_mtok = -1

    assert_not model.valid?
    assert model.errors.key?(:capabilities)
    assert model.errors.key?(:input_cost_per_mtok)
  end

  test "a model's number too big for its column is refused, not raised on save" do
    model = ai_models(:qwen)
    fields = %i[batch_size context_window embedding_dimensions max_output_tokens]

    assert_not model.update(fields.index_with(3_000_000_000))
    assert_equal fields, model.errors.attribute_names.sort
  end

  test "a route needs a real feature, a prompt that exists, and thinking for a reasoning effort" do
    route = AiRoute.new(feature: "categorize", position: 9, ai_model: ai_models(:qwen))
    assert route.valid?, route.errors.full_messages.to_sentence

    route.feature = "astrology"
    assert route.errors.tap { route.valid? }.key?(:feature)

    route.feature = "categorize"
    route.prompt = "no_such_prompt"
    route.reasoning_effort = "high"
    assert_not route.valid?
    assert route.errors.of_kind?(:prompt, :missing_prompt)
    assert route.errors.of_kind?(:reasoning_effort, :needs_thinking)
  end

  test "a saved change tells every process its snapshot is out of date" do
    Ai::Config.expects(:expire).at_least_once

    ai_models(:qwen).update!(context_window: 4096)
  end
end
