require "test_helper"

# The `generate` half of the transport contract: what each JSON mode sends, the
# `auto` chain, the 400 retry without format and effort (#3605), reasoning effort in both API
# forms, tolerant parsing, an answer cut at the output limit, and Anthropic's native structured
# output. Stubbed through WebMock; the live cassettes are in
# test/models/ai/live/.
class AiTransportGenerateTest < ActiveSupport::TestCase
  ai_capsule!
  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze
  CHAT_URL = "https://llm.example.test/v1/chat/completions".freeze
  RESPONSES_URL = "https://api.openai.example.test/v1/responses".freeze
  MESSAGES_URL = "https://anthropic.example.test/v1/messages".freeze

  SCHEMA = {
    type: "object",
    properties: {
      items: {
        type: "array",
        items: { type: "object", properties: { id: { type: "string" }, name: { type: %w[string null] } },
                 required: %w[id name], additionalProperties: false }
      }
    },
    required: %w[items],
    additionalProperties: false
  }.freeze

  FULL = { items: [ { id: "a", name: "Amazon" }, { id: "b", name: "Netflix" } ] }.freeze
  BLANK = { items: [ { id: "a", name: nil }, { id: "b", name: nil } ] }.freeze

  test "strict sends the schema as a strict response_format" do
    requests = stub_chat(answer(FULL))

    response = generate(json_mode: :strict)

    format = requests.first["response_format"]
    assert_equal "json_schema", format["type"]
    assert_equal true, format.dig("json_schema", "strict")
    assert_equal "items_schema", format.dig("json_schema", "name")
    assert_equal FULL.deep_stringify_keys, response.json
    assert_equal :strict, response.json_mode
  end

  test "auto moves from strict to json_object when most items come back blank, keeping the effort" do
    requests = stub_chat(answer(BLANK), answer(FULL))

    response = generate(json_mode: :auto, reasoning_effort: "low", failed_ratio: method(:blank_share))

    assert_equal %w[json_schema json_object], requests.map { _1.dig("response_format", "type") }
    assert_equal %w[low low], requests.map { _1["reasoning_effort"] }
    assert_equal :json_object, response.json_mode
    assert_equal 2, response.usage.output_tokens / 5
  end

  test "auto moves on when the answer doesn't parse, and stops at none" do
    requests = stub_chat(answer("not json"), answer("still not"), answer("```json\n#{FULL.to_json}\n```"))

    response = generate(json_mode: :auto)

    assert_equal [ "json_schema", "json_object", nil ], requests.map { _1.dig("response_format", "type") }
    assert_equal :none, response.json_mode
  end

  test "blanks are a normal answer without a failed_ratio, so auto keeps strict's answer" do
    requests = stub_chat(answer(BLANK))

    assert_equal :strict, generate(json_mode: :auto).json_mode
    assert_equal 1, requests.size
  end

  test "a 400 about the JSON mode retries once in none mode without the effort" do
    requests = stub_chat(error(400, "'response_format.type' must be 'json_schema' or 'text'"), answer(FULL))

    response = generate(json_mode: :auto, reasoning_effort: "high")

    assert_equal [ "json_schema", nil ], requests.map { _1.dig("response_format", "type") }
    assert_equal [ "high", nil ], requests.map { _1["reasoning_effort"] }
    assert_equal :none, response.json_mode
  end

  test "json_object sends no schema, and a 400 about it retries once in none, as main's bill setup did" do
    requests = stub_chat(error(400, "response_format json_object is not supported"), answer(FULL))

    response = generate(json_mode: :json_object)

    assert_equal [ "json_object", nil ], requests.map { _1.dig("response_format", "type") }
    assert_nil requests.first.dig("response_format", "json_schema")
    assert_equal :none, response.json_mode
  end

  test "a 400 about anything else ends the call" do
    requests = stub_chat(error(400, "image input is not supported by this model"))

    assert_raises(Ai::Error::Refused) { generate(json_mode: :auto) }
    assert_equal 1, requests.size
  end

  test "a 400 that names neither, to a request with an effort, retries once without the effort (Gemini)" do
    requests = stub_chat(error(400, "Request contains an invalid argument."), answer(FULL))

    response = generate(json_mode: :strict, reasoning_effort: "none")

    assert_equal [ "none", nil ], requests.map { _1["reasoning_effort"] }
    assert_equal :none, response.json_mode
  end

  test "the same 400 without an effort ends the call" do
    requests = stub_chat(error(400, "Request contains an invalid argument."))

    assert_raises(Ai::Error::Refused) { generate(json_mode: :strict) }
    assert_equal 1, requests.size
  end

  test "OpenRouter's reasoning-is-mandatory 400 isn't read as a JSON-mode rejection" do
    stub_chat(error(400, "Reasoning is mandatory for this endpoint and cannot be disabled"))

    assert_raises(Ai::Error::Refused) { generate(json_mode: :strict, reasoning_effort: "none") }
  end

  test "none sends no response_format; effort none on a llama.cpp preset turns thinking off its way" do
    plain = stub_chat(answer(FULL))
    generate(json_mode: :none, reasoning_effort: "none")
    assert_nil plain.first["response_format"]
    assert_equal "none", plain.first["reasoning_effort"]

    WebMock.reset!
    llama = stub_chat(answer(FULL))
    generate(json_mode: :none, reasoning_effort: "none", endpoint: { preset: :llama_cpp })
    assert_nil llama.first["reasoning_effort"]
    assert_equal({ "enable_thinking" => false }, llama.first["chat_template_kwargs"])
  end

  test "a think block, fences and prose around the JSON are parsed" do
    stub_chat(answer("<think>the user wants JSON</think>\nHere you go:\n```json\n#{FULL.to_json}\n```\nDone."))

    assert_equal FULL.deep_stringify_keys, generate(json_mode: :none).json
  end

  test "an answer whose text holds <think> parses as it is" do
    stub_chat(answer('{"items": [{"id": "a", "name": "<think> Coffee"}]}'))

    assert_equal({ "items" => [ { "id" => "a", "name" => "<think> Coffee" } ] }, generate(json_mode: :none).json)
  end

  test "fenced JSON whose text holds <think> parses as it is" do
    stub_chat(answer("```json\n{\"items\": [{\"id\": \"a\", \"name\": \"<think> Coffee\"}]}\n```"))

    assert_equal({ "items" => [ { "id" => "a", "name" => "<think> Coffee" } ] }, generate(json_mode: :none).json)
  end

  test "a closed think block with no answer after it is unusable, not read as the answer" do
    stub_chat(answer("<think>#{FULL.to_json}</think>"))

    assert_raises(Ai::Error::InvalidOutput) { generate(json_mode: :none) }
  end

  test "a fenced draft inside a closed think block with no answer after it is unusable" do
    stub_chat(answer("<think>Draft:\n```json\n#{FULL.to_json}\n```\n</think>"))

    assert_raises(Ai::Error::InvalidOutput) { generate(json_mode: :none) }
  end

  test "a fenced draft inside a think block loses to the answer after it" do
    draft = { items: [ { id: "a", name: "Draft" }, { id: "b", name: "Draft" } ] }
    stub_chat(answer("<think>```json\n#{draft.to_json}\n```</think>\nFinal: #{FULL.to_json}"))

    assert_equal FULL.deep_stringify_keys, generate(json_mode: :none).json
  end

  test "a bare array with prose around it is the array, not the first object inside it" do
    stub_chat(answer("Here: [#{FULL[:items].first.to_json}] Done."))

    assert_equal [ FULL[:items].first.deep_stringify_keys ], generate(json_mode: :none).json
  end

  test "a fence that was never closed still parses" do
    stub_chat(answer("```json\n#{FULL.to_json}"))

    assert_equal FULL.deep_stringify_keys, generate(json_mode: :none).json
  end

  test "a think block that was never closed swallows the answer" do
    stub_chat(answer("<think>still reasoning, never closed, so nothing else reaches the parser\n#{FULL.to_json}"))

    assert_raises(Ai::Error::InvalidOutput) { generate(json_mode: :none) }
  end

  test "an answer cut at the output limit is OutputCut, so the batch is split" do
    stub_chat(answer('{"items": [{"id": "a", "na', finish_reason: "length"))

    assert_raises(Ai::Error::OutputCut) { generate(json_mode: :strict) }
  end

  test "an answer cut at the output limit is OutputCut even when what came back parses" do
    stub_chat(answer('{"items": [{"id": "a", "name": "A"}]}', finish_reason: "length"))

    assert_raises(Ai::Error::OutputCut) { generate(json_mode: :strict) }
  end

  test "an explicit mode stays when its answer doesn't parse" do
    requests = stub_chat(answer("no"), answer(FULL))

    assert_raises(Ai::Error::InvalidOutput) { generate(json_mode: :strict) }
    assert_equal 1, requests.size
  end

  test "an answer that never parses is InvalidOutput" do
    stub_chat(answer("no"), answer("nope"))

    assert_raises(Ai::Error::InvalidOutput) { generate(json_mode: :strict) }
  end

  test "the Responses API takes the strict schema and the effort as reasoning.effort" do
    requests = stub_json(RESPONSES_URL, [ 200, responses_answer(FULL) ])
    endpoint = ai_endpoint(name: "openai", preset: :openai, base_url: "https://api.openai.example.test/v1", responses_api: true)

    response = generate(json_mode: :none, reasoning_effort: "low", endpoint_value: endpoint)

    assert_equal "json_schema", requests.first.dig("text", "format", "type")
    assert_equal true, requests.first.dig("text", "format", "strict")
    assert_equal({ "effort" => "low" }, requests.first["reasoning"].slice("effort"))
    assert_equal FULL.deep_stringify_keys, response.json
  end

  test "a Responses API 400 to a request with an effort retries once without the effort" do
    requests = stub_json(RESPONSES_URL, error(400, "Request contains an invalid argument."), [ 200, responses_answer(FULL) ])
    endpoint = ai_endpoint(name: "openai", preset: :openai, base_url: "https://api.openai.example.test/v1", responses_api: true)

    response = generate(json_mode: :none, reasoning_effort: "low", endpoint_value: endpoint)

    assert_equal({ "effort" => "low" }, requests.first["reasoning"].slice("effort"))
    assert_nil requests.second["reasoning"]
    assert_equal FULL.deep_stringify_keys, response.json
  end

  test "an Anthropic answer cut at max_tokens is OutputCut, so the batch is split" do
    stub_json(MESSAGES_URL, [ 200, anthropic_answer(FULL, stop_reason: "max_tokens") ])
    endpoint = ai_endpoint(name: "anthropic", protocol: :anthropic, base_url: "https://anthropic.example.test")

    assert_raises(Ai::Error::OutputCut) { generate(json_mode: :strict, endpoint_value: endpoint) }
  end

  test "Anthropic gets the schema as native structured output, with no tool" do
    requests = stub_json(MESSAGES_URL, [ 200, anthropic_answer(FULL) ])
    endpoint = ai_endpoint(name: "anthropic", protocol: :anthropic, base_url: "https://anthropic.example.test")

    response = generate(json_mode: :auto, endpoint_value: endpoint, max_output_tokens: 4096)

    body = requests.first
    assert_equal "json_schema", body.dig("output_config", "format", "type")
    assert_nil body["tools"]
    assert_nil body["tool_choice"]
    assert_equal 4096, body["max_tokens"]
    assert_nil body["thinking"]
    assert_equal FULL.deep_stringify_keys, response.json
  end

  test "Claude gets the thinking asked for, its own off switch, and one more try without it when it's refused" do
    endpoint = ai_endpoint(name: "anthropic", protocol: :anthropic, base_url: "https://anthropic.example.test")
    claude = "claude-opus-4-6"
    low = stub_json(MESSAGES_URL, [ 200, anthropic_answer(FULL) ])
    generate(json_mode: :auto, reasoning_effort: "low", endpoint_value: endpoint, max_output_tokens: 4096, model_name: claude)
    assert_equal "low", low.sole.dig("output_config", "effort")

    WebMock.reset!
    off = stub_json(MESSAGES_URL, [ 200, anthropic_answer(FULL) ])
    generate(json_mode: :auto, reasoning_effort: "none", endpoint_value: endpoint, max_output_tokens: 4096, model_name: claude)
    assert_equal "disabled", off.sole.dig("thinking", "type")

    WebMock.reset!
    refused = stub_json(MESSAGES_URL, error(400, "thinking is not supported"), [ 200, anthropic_answer(FULL) ])
    response = generate(json_mode: :auto, reasoning_effort: "high", endpoint_value: endpoint, max_output_tokens: 4096, model_name: claude)
    assert_nil refused.last["thinking"]
    assert_equal FULL.deep_stringify_keys, response.json
  end

  test "Anthropic gets numeric limits in the description, which it accepts, not as keywords" do
    requests = stub_json(MESSAGES_URL, [ 200, anthropic_answer({ day: 3 }) ])
    endpoint = ai_endpoint(name: "anthropic", protocol: :anthropic, base_url: "https://anthropic.example.test")
    schema = { type: "object", properties: { day: { type: %w[integer null], minimum: 1, maximum: 31 } },
               required: %w[day], additionalProperties: false }

    generate(json_mode: :auto, endpoint_value: endpoint, schema:)

    day = requests.first.dig("output_config", "format", "schema", "properties", "day")
    assert_equal({ "type" => %w[integer null], "description" => "minimum 1, maximum 31" }, day)
    assert_equal 1, schema.dig(:properties, :day, :minimum), "the generation's own schema keeps its limits"
  end

  test "Anthropic keeps a field named like a schema keyword and still moves a numeric field's limits" do
    requests = stub_json(MESSAGES_URL, [ 200, anthropic_answer({ type: "a", minimum: 1, day: 3 }) ])
    endpoint = ai_endpoint(name: "anthropic", protocol: :anthropic, base_url: "https://anthropic.example.test")
    schema = { type: "object",
               properties: { type: { type: "string" }, minimum: { type: "integer" }, day: { type: "integer", minimum: 1, maximum: 31 } },
               required: %w[type minimum day], additionalProperties: false }

    generate(json_mode: :auto, endpoint_value: endpoint, schema:)

    properties = requests.first.dig("output_config", "format", "schema", "properties")
    assert_equal %w[type minimum day], properties.keys
    assert_equal({ "type" => "string" }, properties["type"])
    assert_equal({ "type" => "integer" }, properties["minimum"])
    assert_equal({ "type" => "integer", "description" => "minimum 1, maximum 31" }, properties["day"])
  end

  test "Anthropic gets a nullable enum as anyOf its values and null, which it accepts" do
    requests = stub_json(MESSAGES_URL, [ 200, anthropic_answer({ frequency: nil, weekday: 2 }) ])
    endpoint = ai_endpoint(name: "anthropic", protocol: :anthropic, base_url: "https://anthropic.example.test")
    schema = { type: "object",
               properties: { frequency: { type: %w[string null], enum: [ "monthly", "yearly", nil ], description: "how often" },
                             weekday: { type: %w[integer null], enum: [ 1, 2, nil ], minimum: 1 } },
               required: %w[frequency weekday], additionalProperties: false }

    response = generate(json_mode: :auto, endpoint_value: endpoint, schema:)

    properties = requests.first.dig("output_config", "format", "schema", "properties")
    assert_equal({ "anyOf" => [ { "type" => "string", "enum" => %w[monthly yearly] }, { "type" => "null" } ], "description" => "how often" },
                 properties["frequency"])
    assert_equal({ "anyOf" => [ { "type" => "integer", "enum" => [ 1, 2 ] }, { "type" => "null" } ], "description" => "minimum 1" },
                 properties["weekday"])
    assert_equal [ "monthly", "yearly", nil ], schema.dig(:properties, :frequency, :enum), "the generation's own schema keeps null in its enum"
    assert_equal({ "frequency" => nil, "weekday" => 2 }, response.json)
  end

  test "a fallback request gets only what's left of the call's budget as its timeout" do
    clock = [ 0.0 ]
    stub_request(:post, CHAT_URL).to_return(
      lambda { |_| clock[0] += 45; { status: 200, headers: JSON_HEADERS, body: answer("not json").last.to_json } },
      { status: 200, headers: JSON_HEADERS, body: answer(FULL).last.to_json }
    )
    timeouts = []
    context = RubyLLM.method(:context)
    recording = ->(&configure) { context.call { |config| configure.call(config).tap { timeouts << config.request_timeout } } }

    Ai::CallContext.stub(:now, -> { clock[0] }) do
      RubyLLM.stub(:context, recording) { generate(json_mode: :auto) }
    end

    assert_equal [ 60, 15 ], timeouts.map(&:round)
  end

  test "the generate.ai event carries the route, the summed usage and the JSON mode" do
    stub_chat(answer(BLANK), answer(FULL))

    events = capture_ai_events { generate(json_mode: :auto, failed_ratio: method(:blank_share)) }

    event = events.find { _1.name == "generate.ai" }
    assert_equal "items", event.payload[:feature]
    assert_equal :json_object, event.payload[:json_mode]
    assert_equal 10, event.payload[:usage].output_tokens
    assert_equal FULL.deep_stringify_keys, event.payload[:output]
  end

  test "the generate.ai event names the models that answered and the effort last sent, also when the call fails" do
    stub_chat(answer("no"), error(400, "Request contains an invalid argument."), answer("nope"))

    events = capture_ai_events { assert_raises(Ai::Error::InvalidOutput) { generate(json_mode: :auto, reasoning_effort: "low") } }

    payload = events.find { _1.name == "generate.ai" }.payload
    assert_equal [ "test-model" ], payload[:answering_models]
    assert_equal "low", payload.dig(:request, :reasoning_effort)
    assert_nil payload[:reasoning_effort]
  end

  test "the generate.ai event counts an effort of none as sent when a server takes it another way" do
    stub_chat(answer(FULL))

    events = capture_ai_events { generate(json_mode: :none, reasoning_effort: "none", endpoint: { preset: :llama_cpp }) }

    assert_equal "none", events.find { _1.name == "generate.ai" }.payload[:reasoning_effort]
  end

  test "Anthropic's generate.ai event names the model that answered and the effort sent" do
    stub_json(MESSAGES_URL, [ 200, anthropic_answer(FULL) ])
    endpoint = ai_endpoint(name: "anthropic", protocol: :anthropic, base_url: "https://anthropic.example.test")

    events = capture_ai_events { generate(json_mode: :auto, reasoning_effort: "high", endpoint_value: endpoint) }

    assert_equal [ [ "test-model" ], "high" ], events.find { _1.name == "generate.ai" }.payload.values_at(:answering_models, :reasoning_effort)
  end

  test "the converse.ai event carries the effort a chat turn sent, and none once a retry dropped it" do
    endpoint = ai_endpoint(name: "llm", base_url: "https://llm.example.test/v1")
    request = Ai::Transport::Base::ConverseRequest.new(feature: :chat, model: ai_model(endpoint:), prompt: "Hello", instructions: "Help.",
                                                       rounds: 1, reasoning_effort: "low")

    { "low" => [ answer("Hi.") ], nil => [ error(400, "Request contains an invalid argument."), answer("Hi.") ] }.each do |sent, answers|
      stub_chat(*answers)
      events = capture_ai_events { Ai::Transport.for(endpoint).converse(request) }

      payload = events.find { _1.name == "converse.ai" }.payload
      assert_equal [ "low", sent, [ "test-model" ] ], [ payload.dig(:request, :reasoning_effort), *payload.values_at(:reasoning_effort, :answering_models) ]
    end
  end

  test "a 503 stays a retryable outage when only another field quotes an image refusal" do
    stub_chat([ 503, { error: { message: "Service unavailable" }, detail: "earlier: image input is not supported" } ])

    assert_raises(Ai::Error::Upstream) { generate(json_mode: :none, endpoint: { max_retries: 0 }) }
  end

  test "a Stop during a retry's backoff sends no further request" do
    requests = stub_chat([ 503, { error: { message: "Service unavailable" } } ], answer(FULL))
    stopped = false
    Ai::Transport::Base.any_instance.stubs(:sleep).with { stopped = true }

    Ai::Sequencer.cancellable(-> { stopped }) do
      assert_raises(Ai::Error::Cancelled) { generate(json_mode: :none, endpoint: { max_retries: 2 }) }
    end
    assert_equal 1, requests.size
  end

  private
    def generate(json_mode:, reasoning_effort: nil, failed_ratio: nil, endpoint: {}, endpoint_value: nil, max_output_tokens: nil, schema: SCHEMA, model_name: nil)
      endpoint_value ||= ai_endpoint(name: "llm", base_url: "https://llm.example.test/v1", **endpoint)
      model = ai_model(endpoint: endpoint_value, max_output_tokens:, **{ name: model_name }.compact)
      request = Ai::Transport::Base::Request.new(
        feature: :items, model:, instructions: "Name each item.", input: "a, b", schema:, schema_name: "items_schema",
        reasoning_effort:, json_mode:, failed_ratio:
      )
      Ai::Transport.for(endpoint_value).generate(request)
    end

    def blank_share(json) = json["items"].count { _1["name"].nil? } / json["items"].size.to_f

    # Answers in order (the last one repeats) and records each request's body once.
    def stub_chat(*bodies) = stub_json(CHAT_URL, *bodies)

    def stub_json(url, *bodies)
      requests = []
      queue = bodies.map { |status, body| { status:, headers: JSON_HEADERS, body: body.to_json } }
      stub_request(:post, url).to_return(lambda do |request|
        requests << JSON.parse(request.body)
        queue.size > 1 ? queue.shift : queue.first
      end)
      requests
    end

    def answer(content, finish_reason: "stop")
      content = content.to_json unless content.is_a?(String)
      [ 200, { id: "c1", model: "test-model", choices: [ { index: 0, message: { role: "assistant", content: }, finish_reason: } ],
               usage: { prompt_tokens: 100, completion_tokens: 5, total_tokens: 105 } } ]
    end

    def error(status, message) = [ status, { error: { message:, type: "invalid_request_error" } } ]

    def responses_answer(json)
      { id: "resp_1", object: "response", status: "completed", model: "test-model",
        output: [ { type: "message", id: "msg_1", role: "assistant", status: "completed",
                    content: [ { type: "output_text", text: json.to_json, annotations: [] } ] } ],
        usage: { input_tokens: 100, output_tokens: 5, total_tokens: 105 } }
    end

    def anthropic_answer(json, stop_reason: "end_turn")
      { id: "m1", type: "message", role: "assistant", model: "test-model", content: [ { type: "text", text: json.to_json } ],
        stop_reason:, usage: { input_tokens: 100, output_tokens: 5 } }
    end
end
