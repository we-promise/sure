require "test_helper"

class Ai::CallContextTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @model = ai_model(name: "test-model")
    stub_request(:post, "https://llm.example.test/v1/chat/completions").to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { id: "c1", model: "test-model", choices: [ { index: 0, message: { role: "assistant", content: "OK" }, finish_reason: "stop" } ],
              usage: { prompt_tokens: 5, completion_tokens: 1, total_tokens: 6 } }.to_json
    )
  end

  test "a RubyLLM request from a thread started inside a call is recorded for the family and the call" do
    call_id = with_ai_call_context(feature: :chat, model: @model, family: @family) do |call|
      Thread.new { Ai::Transport.for(@model.endpoint).send(:probe_chat, @model) }.join
      call.call_id
    end

    row = @family.llm_usages.find_by!(call_id: call_id)
    assert_equal "chat", row.operation
  end

  test "the session id is the job's correlation id, else the call's own id, else nil" do
    assert_nil Ai::CallContext.session_id

    with_ai_call_context(model: @model) { |call| assert_equal call.call_id, Ai::CallContext.session_id }

    Ai::CallContext.job("pdf_import:42") do
      with_ai_call_context(model: @model) { assert_equal "pdf_import:42", Ai::CallContext.session_id }
    end
  end

  test "a request carries the endpoint's {session_id} header filled with its job's id" do
    model = ai_model(endpoint: ai_endpoint(extra_headers: { "x-opencode-session" => "{session_id}" }))

    Ai::CallContext.job("pdf_import:42") do
      with_ai_call_context(model:) { Ai::Transport.for(model.endpoint).send(:probe_chat, model) }
    end

    assert_requested :post, "https://llm.example.test/v1/chat/completions", headers: { "x-opencode-session" => "pdf_import:42" }
  end

  test "a request that would start after the attempt's budget raises Timeout and isn't sent" do
    error = assert_raises(Ai::Error::Timeout) do
      with_ai_call_context(model: @model, budget: 0) do
        Ai::Transport.for(@model.endpoint).send(:probe_chat, @model)
      end
    end

    assert_match(/time budget/, error.message)
    assert_not_requested :post, "https://llm.example.test/v1/chat/completions"
  end

  test "a retry whose wait would outlast the attempt's budget isn't made" do
    model = ai_model(name: "test-model", endpoint: ai_endpoint(name: "test", base_url: "https://llm.example.test/v1", max_retries: 3))
    transport = Ai::Transport.for(model.endpoint)
    transport.stubs(:retry_delay).returns(5)
    transport.expects(:sleep).never
    tries = 0

    with_ai_call_context(model:, budget: 2) do
      assert_raises(Ai::Error::Upstream) { transport.send(:attempt) { tries += 1; raise Ai::Error::Upstream, "busy" } }
    end

    assert_equal 1, tries
  end

  test "an answer that arrives after the budget is spent is a Timeout, not a pass" do
    model = ai_model(name: "test-model")
    transport = Ai::Transport.for(model.endpoint)

    with_ai_call_context(model:, budget: 1) do |call|
      error = assert_raises(Ai::Error::Timeout) do
        transport.send(:attempt) { Ai::CallContext.stubs(:now).returns(call.deadline + 0.1); :ok }
      end
      assert_match(/before the answer arrived/, error.message)
    end
  end

  test "an error with no Ai::Error is scrubbed before it goes on the request event" do
    instrumenter = Ai::Transport::Instrumenter.new(nil, map_error: ->(_) { }, scrub: ->(text) { text.gsub("sk-secret", "[REDACTED]") })
    payload = {}

    assert_raises(RuntimeError) { instrumenter.instrument("request.ruby_llm", payload) { raise "failed with sk-secret" } }
    assert_equal({ error: "failed with [REDACTED]", error_class: "RuntimeError" }, payload[:ai_error])
  end
end
