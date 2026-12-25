require "test_helper"

class Ai::Health::ProbeTest < ActiveSupport::TestCase
  ai_capsule!
  CHAT = "https://llm.example.test/v1/chat/completions".freeze

  setup do
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)
  end

  test "a model gets whether it's up, then each capability it declares that a feature uses" do
    assert_equal %i[chat tools structured_output vision documents], checks(%i[tools streaming vision documents structured_output calibrated_confidence])
    assert_equal %i[embedding], checks(%i[embedding])
    assert_equal %i[chat], checks(%i[streaming vision]), "page images are only read by a model that answers in JSON"
    assert_equal %i[models], checks(%i[], probe_check: :models)
    assert_equal %i[judge], Ai::Health::Probe.new(Ai::Config.current.model("jev", "jev-latest")).checks
  end

  test "an external assistant is only asked for its models, never for a chat turn" do
    models = stub_request(:get, "https://agent.example.test/v1/models").to_return(json(data: [ { id: "openclaw/main" } ]))

    results = Ai::Health::Probe.new(Ai::Config.current.model("agent", "openclaw/main")).call

    assert_equal [ :models ], results.keys
    assert_requested models
    assert_not_requested :post, /.*/
  end

  test "a check goes to the model's own server, with its key, headers and timeout, and isn't retried" do
    endpoint = ai_endpoint(api_key: "own-key", extra_headers: { "X-Gateway" => "abc" }, timeout_seconds: 7, max_retries: 3, probe_check: :chat)
    request = stub_request(:post, CHAT).with(headers: { "Authorization" => "Bearer own-key", "X-Gateway" => "abc" }).to_return(status: 503)

    result = probe(%i[streaming], endpoint:).reach

    assert result.failing?
    assert_equal [ :request_failed, 503 ], [ result.failure_code, result.http_status ]
    assert_requested request, times: 1
    assert_equal 7, Ai::Health::Probe.new(ai_model(endpoint:)).model.endpoint.timeout_seconds
  end

  test "the capabilities aren't asked of a model that can't be reached" do
    request = stub_request(:post, CHAT).to_raise(Errno::ECONNREFUSED)

    probe = probe(%i[tools structured_output])
    results = probe.call

    assert_equal({ chat: :unreachable }, results.transform_values(&:failure_code))
    assert_kind_of Ai::Error::Unreachable, probe.error
    assert_requested request, times: 1
  end

  test "a model its server doesn't list is still asked for what it declares" do
    stub_request(:get, "https://llm.example.test/v1/models").to_return(json(data: [ { id: "another" } ]))
    stub_request(:post, CHAT).to_return(json(tool_answer))

    results = probe(%i[tools], endpoint: ai_endpoint(probe_check: :models)).call

    assert_equal :model_not_available, results[:models].failure_code
    assert results[:tools].passing?
  end

  test "the tools check sends the assistant's kind of tool and passes when the model calls it" do
    request = stub_request(:post, CHAT).with { |sent| JSON.parse(sent.body).dig("tools", 0, "function", "name") == Ai::Transport::Base::PROBE_TOOL_NAME }
                                       .to_return(json(tool_answer))

    assert tools_result.passing?
    assert_requested request
  end

  test "a model that answers without calling the tool fails the tools check" do
    stub_request(:post, CHAT).to_return(json(text_answer("ok")))

    assert_equal :no_tool_call, tools_result.failure_code
  end

  test "a refusal is blamed on the tools only when the same request lands without them" do
    with_tools = stub_request(:post, CHAT).with { JSON.parse(_1.body).key?("tools") }.to_return(status: 404, body: "{}")
    without = stub_request(:post, CHAT).with { !JSON.parse(_1.body).key?("tools") }.to_return(json(text_answer("ok")))
    assert_equal :tools_refused, tools_result.failure_code
    assert_requested with_tools
    assert_requested without
    WebMock.reset!

    stub_request(:post, CHAT).to_return(status: 404, body: "{}")
    assert_not_equal :tools_refused, tools_result.failure_code
  end

  test "a tool refusal whose plain request finds the host busy waits for the host" do
    Ai::Transport::Compatible.any_instance.stubs(:probe).with(anything, :tools).raises(Ai::Error::Refused.new("404", status: 404))
    Ai::Transport::Compatible.any_instance.stubs(:probe).with(anything, :chat).raises(Ai::Error::Busy, "full")

    assert_raises(Ai::Error::Busy) { tools_result }
  end

  test "another model's empty answer or missing tool call isn't counted as an answer" do
    other = ->(message) { { id: "c", model: "vendor/picked", choices: [ { index: 0, finish_reason: "stop", message: { role: "assistant", **message } } ] } }
    model = ai_model(name: "openrouter/auto", endpoint: ai_endpoint(probe_check: :chat), capabilities: %i[tools streaming])

    stub_request(:post, CHAT).to_return(json(other.call(content: " ")))
    assert_equal :invalid_response, Ai::Health::Probe.new(model).reach.failure_code

    stub_request(:post, CHAT).to_return(json(other.call(content: "no tools here")))
    assert_equal :no_tool_call, Ai::Health::Probe.new(model).call[:tools].failure_code
  end

  test "a server with no models list still gets the model's own checks" do
    stub_request(:get, "https://llm.example.test/v1/models").to_return(status: 404, body: '{"error":"route not found"}')
    embed = stub_request(:post, "https://llm.example.test/v1/embeddings").to_return(json(data: [ { embedding: [ 0.1, 0.2 ], index: 0 } ], model: "test-model"))

    results = probe(%i[embedding], endpoint: ai_endpoint(probe_check: :models)).call

    assert_equal :request_failed, results[:models].failure_code
    assert results[:embedding].passing?
    assert_requested embed
  end

  test "an answer in JSON is read from the made-up statement, as PDF import reads one" do
    requests = stub_ai(:probe) { { document_type: "bank_statement", summary: "A synthetic statement.", extracted_data: { institution_name: Ai::Health::SyntheticPdf::INSTITUTION } } }

    result = capability_result(:structured_output)

    assert_equal 1, requests.size
    assert_includes requests.sole.input, Ai::Health::SyntheticPdf::INSTITUTION
    assert result.passing?, result.failure_code
  end

  test "a page the worker can't render isn't blamed on the model" do
    { missing_binary: :missing_binary, failed: :render_failed, blank_page: :render_failed }.each do |code, shown|
      DocumentFile::PageImages.stubs(:render).raises(DocumentFile::Error.new("pdftoppm", code:))

      assert_equal shown, capability_result(:vision).failure_code
    end
  end

  test "a model that takes no images says so" do
    DocumentFile::PageImages.stubs(:render).returns([ "png" ])
    stub_ai(:probe, raises: Ai::Error::UnsupportedInput.new("image input is not supported", status: 500))

    assert_equal :images_refused, capability_result(:vision).failure_code
  end

  test "a check neither skips nor marks down production's routes" do
    stub_ai(:probe, raises: Ai::Error::Timeout.new("slow"))
    Ai::DownMarks.expects(:mark).never
    Ai::DownMarks.expects(:state).never

    assert_equal :timeout, capability_result(:documents).failure_code
  end

  test "a Jev server gets a question it can answer" do
    asked = stub_request(:post, %r{/v1/systemone\z}).to_return_json(body: {
      id: "check", model: "jev-latest", usage: { input_tokens: 1, output_tokens: 1 },
      answers: { category: { type: "choice", choice: "Groceries", confidence: 0.9, probabilities: { "Groceries" => 0.9, "Salary" => 0.1 } } }
    })

    assert Ai::Health::Probe.new(Ai::Config.current.model("jev", "jev-latest")).call[:judge].passing?
    assert_requested asked
  end

  test "Jev judges one made-up transaction" do
    requests = stub_ai(:probe) { |request| request.states.keys.index_with { { category: "Groceries" } } }

    assert Ai::Health::Probe.new(Ai::Config.current.model("jev", "jev-latest")).call[:judge].passing?
    assert_equal 1, requests.sole.states.size
  end

  test "a failed check is recorded with the endpoint's name, never its address or key" do
    stub_request(:post, /.*/).to_return(status: 401, body: "{}")
    endpoint = ai_endpoint(api_key: "sk-own", base_url: "https://user:hunter2@llm.example.test/gw-k3y/v1", probe_check: :chat)
    DebugLogEntry.expects(:capture).with do |entry|
      entry[:category] == "ai_health" && entry[:metadata][:failure_code] == :unauthorized &&
        entry[:metadata][:endpoint] == endpoint.name && !entry.to_s.match?(/sk-own|hunter2|gw-k3y/)
    end

    probe(%i[streaming], endpoint:).reach
  end

  test "every failure a check can report has words on the health page" do
    codes = %i[model_not_available other_model no_credit unauthorized unreachable invalid_response timeout request_failed no_tool_call tools_refused
               images_refused missing_binary render_failed extension_not_available]

    codes.each { assert I18n.exists?("settings.ai.health.failures.#{_1}", :en), _1 }
  end

  private
    def probe(capabilities, endpoint: ai_endpoint(probe_check: :chat)) = Ai::Health::Probe.new(ai_model(endpoint:, capabilities:))

    def checks(capabilities, probe_check: :chat) = probe(capabilities, endpoint: ai_endpoint(probe_check:)).checks

    def tools_result = capability_result(:tools)

    # One capability's result, with the model already found up.
    def capability_result(name)
      probe = probe([ name, :structured_output ].uniq)
      probe.stubs(:reach).returns(Ai::Health::Result.new(status: :passing))
      probe.stubs(:checks).returns([ :chat, name ])
      probe.call.fetch(name)
    end

    def json(body) = { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }

    def text_answer(content) = { id: "c", model: "test-model", choices: [ { index: 0, finish_reason: "stop", message: { role: "assistant", content: } } ] }

    def tool_answer
      call = { id: "call_1", type: "function", function: { name: Ai::Transport::Base::PROBE_TOOL_NAME, arguments: '{"status":"ok"}' } }
      { id: "c", model: "test-model", choices: [ { index: 0, finish_reason: "tool_calls", message: { role: "assistant", tool_calls: [ call ] } } ] }
    end
end
