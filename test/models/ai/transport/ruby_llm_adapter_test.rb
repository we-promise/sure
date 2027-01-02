require "test_helper"

class Ai::Transport::RubyLlmAdapterTest < ActiveSupport::TestCase
  ai_capsule!
  CHAT_URL = "https://llm.example.test/v1/chat/completions".freeze

  setup do
    @transport = Ai::Transport.for(ai_endpoint(api_key: "sk-test-secret-123456"))
  end

  test "an option RubyLLM refuses becomes Refused" do
    error = assert_raises(Ai::Error::Refused) do
      @transport.send(:mapping_errors) { RubyLLM::Attachment.new("statement.pdf", resolution: :huge) }
    end

    assert_match "resolution must be one of", error.message
  end

  test "an attachment the provider can't take is Refused, not an unusable answer" do
    error = assert_raises(Ai::Error::Refused) do
      @transport.send(:mapping_errors) { raise RubyLLM::UnsupportedAttachmentError, "audio/mpeg" }
    end

    assert_match "Unsupported attachment type: audio/mpeg", error.message
  end

  test "an ArgumentError from Sure's own code stays a bug" do
    assert_raises(ArgumentError) { @transport.send(:mapping_errors) { Integer("not a number") } }
  end

  test "a wrong call into RubyLLM stays a bug" do
    assert_raises(ArgumentError) { @transport.send(:mapping_errors) { RubyLLM::Attachment.new } }
  end

  test "the RubyLLM context for chat completions splits think tags, so answers are what's parsed" do
    context = @transport.send(:ruby_llm_context)

    assert_equal true, context.config.split_think_tags
  end

  test "a generation carries the endpoint's {session_id} headers, filled with its job's correlation id" do
    generate(extra_headers: { "x-opencode-session" => "{session_id}", "X-Team" => "home" }, job: "pdf_import:42")

    assert_requested :post, CHAT_URL, headers: { "x-opencode-session" => "pdf_import:42", "X-Team" => "home" }
  end

  test "a generation outside a job takes its own call id as the session" do
    generate(extra_headers: { "x-opencode-session" => "{session_id}" })

    assert_requested :post, CHAT_URL, headers: { "x-opencode-session" => /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/ }
  end

  test "a generation without a session id sends the static headers only" do
    Ai::CallContext.stubs(:session_id).returns("")

    generate(extra_headers: { "x-opencode-session" => "{session_id}", "X-Team" => "home" }, job: "pdf_import:42")

    assert_requested(:post, CHAT_URL) { |request| request.headers["X-Team"] == "home" && !request.headers.key?("X-Opencode-Session") }
  end

  test "a persisted chat's run counts as crashed only after a request could have waited its whole timeout" do
    assert_operator Ai::Transport.for(ai_endpoint(name: "agent", timeout_seconds: 900)).send(:ruby_llm_context).config.max_run_time, :>, 900
    assert_equal 600, @transport.send(:ruby_llm_context, timeout: 30).config.max_run_time
  end

  # RubyLLM strips one provider's reasoning before another sees it, so each endpoint is a provider
  # of its own, and each reads its own protocol setting.
  test "each endpoint chats as a RubyLLM provider of its own, on its own protocol" do
    local = Ai::Transport.for(ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1"))
    cloud = Ai::Transport.for(ai_endpoint(name: "openai", preset: :openai, responses_api: true))

    slugs = [ local, cloud ].map { _1.send(:chat_provider) }

    assert_match(/\Asure_gpu_\h{8}\z/, slugs.first.to_s)
    assert_match(/\Asure_openai_\h{8}\z/, slugs.last.to_s)
    assert_equal slugs.map(&:to_s), slugs.map { RubyLLM::Provider.providers.fetch(_1).slug }
    assert_equal :chat_completions, local.send(:ruby_llm_context).config.public_send(:"#{slugs.first}_protocol")
    assert_equal :responses, cloud.send(:ruby_llm_context).config.public_send(:"#{slugs.last}_protocol")
  end

  # RubyLLM makes method names from a provider's name.
  test "an endpoint's name can hold any character" do
    [ "my-gpu", "Café (GPU 2)", "llama.cpp" ].each do |name|
      transport = Ai::Transport.for(ai_endpoint(name:, extra_headers: { "X-Route" => "a" }))

      assert_nothing_raised { transport.send(:ruby_llm_context) }
      assert_match(/\A\w+\z/, transport.send(:embed_provider).to_s)
    end
  end

  test "a local endpoint chats over chat completions and OpenAI over the Responses API" do
    local = ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1", streaming: false)
    cloud = ai_endpoint(name: "openai", preset: :openai, base_url: "https://api.openai.com/v1", responses_api: true, streaming: false)
    completions = stub_request(:post, "http://gpu.local:8080/v1/chat/completions").to_return(json(
      id: "1", model: "qwen3-8b", choices: [ { index: 0, message: { role: "assistant", content: "Local." }, finish_reason: "stop" } ]
    ))
    responses = stub_request(:post, "https://api.openai.com/v1/responses").to_return(json(
      id: "resp_1", object: "response", status: "completed", model: "gpt-5",
      output: [ { type: "message", role: "assistant", content: [ { type: "output_text", text: "Cloud." } ] } ]
    ))

    [ [ local, "qwen3-8b" ], [ cloud, "gpt-5" ] ].each do |endpoint, model|
      chat = chats(:one)
      chat.messages.create!(role: "user", content: "Hello?")
      with_ai_capsule { Ai::Transport.for(endpoint).converse(Ai::Transport::Base::ConverseRequest.new(
        feature: :chat, model: ai_model(name: model, endpoint:), chat: Chat.find(chat.id), instructions: nil, rounds: 1
      )) }
    end

    assert_requested completions, times: 1
    assert_requested responses, times: 1
  end

  private
    def json(body) = { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }

    # One structured-output call, the path a PDF import takes, against an endpoint with these headers.
    def generate(extra_headers:, job: nil)
      stub_request(:post, CHAT_URL).to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { id: "c1", model: "test-model",
                choices: [ { index: 0, message: { role: "assistant", content: '{"items":["a","b"]}' }, finish_reason: "stop" } ],
                usage: { prompt_tokens: 5, completion_tokens: 3, total_tokens: 8 } }.to_json
      )
      endpoint = ai_endpoint(extra_headers:)
      request = Ai::Transport::Base::Request.new(
        feature: :bill_setup, model: ai_model(endpoint:), family: families(:dylan_family), instructions: "List the items.", input: "a, b",
        schema: { type: "object", properties: { items: { type: "array", items: { type: "string" } } }, required: %w[items], additionalProperties: false },
        schema_name: "items_schema"
      )

      call = -> { Ai::Transport.for(endpoint).generate(request) }
      job ? Ai::CallContext.job(job, &call) : call.call
    end
end
