require "test_helper"

class Ai::Instrumentation::UsageSubscriberTest < ActiveSupport::TestCase
  ai_capsule!
  URL = "https://llm.example.test/v1/chat/completions".freeze
  OK = { id: "c1", model: "gpt-4.1-2025-04-14", choices: [ { index: 0, message: { role: "assistant", content: "OK" }, finish_reason: "stop" } ],
         usage: { prompt_tokens: 1_200, completion_tokens: 30, total_tokens: 1_230, prompt_tokens_details: { cached_tokens: 1_000 } } }.freeze

  setup do
    @family = families(:dylan_family)
    @endpoint = ai_endpoint(name: "openai", max_retries: 2)
    @model = ai_model(name: "gpt-4.1", endpoint: @endpoint)
    @transport = Ai::Transport.for(@endpoint)
    Ai::Transport::Base.any_instance.stubs(:retry_delay).returns(0)
  end

  test "each request of a call is one row, grouped by the call id" do
    stub_request(:post, URL).to_return({ status: 503, body: { error: { message: "busy" } }.to_json, headers: json },
                                       { status: 200, body: OK.to_json, headers: json })

    call_id = run_call(feature: :bill_setup)

    rows = @family.llm_usages.where(call_id:).order(:created_at)
    assert_equal %w[failed succeeded], rows.map(&:status)
    assert_equal [ "bill_setup" ], rows.map(&:operation).uniq
    assert_equal [ "openai" ], rows.map(&:provider).uniq
    assert_equal [ "gpt-4.1" ], rows.map(&:model).uniq

    succeeded = rows.last
    assert_equal 1_200, succeeded.prompt_tokens, "the prompt counts cached tokens"
    assert_equal 1_000, succeeded.cache_read_tokens
    assert_equal 30, succeeded.completion_tokens
    assert_in_delta 0.00114, succeeded.estimated_cost, 1e-9, "RubyLLM's price for the model, cache reads at the cached rate"
  end

  test "a model's own prices replace RubyLLM's, and clearing them takes effect on the next call" do
    unlisted = ai_model(name: "sure-usage-test-model", endpoint: @endpoint)

    assert_nil cost_on(unlisted), "RubyLLM lists no price for it"
    assert_in_delta (200 * 10.0 + 1_000 * 1.0 + 30 * 100.0) / 1_000_000,
                    cost_on(unlisted.with(prices: { input: 10.0, output: 100.0, cache_read: 1.0 })), 1e-9
    assert_nil cost_on(unlisted)
  end

  test "one model on two endpoints costs what each endpoint charges" do
    dear = ai_model(name: "shared-model", endpoint: ai_endpoint(name: "dear"), prices: { input: 10, output: 0 })
    cheap = ai_model(name: "shared-model", endpoint: ai_endpoint(name: "cheap"), prices: { input: 1, output: 0 })

    assert_in_delta 0.012, cost_on(dear), 1e-9
    assert_in_delta 0.0012, cost_on(cheap), 1e-9
  end

  test "a model priced without a cache rate bills cached tokens at its input rate, not as unknown" do
    model = ai_model(name: "sure-usage-test-model", endpoint: @endpoint, prices: { input: 10, output: 100 })

    assert_in_delta (1_200 * 10 + 30 * 100) / 1_000_000.0, cost_on(model), 1e-9
  end

  test "Mistral and Gemini models cost what their own provider lists, with a preset or only its URL" do
    { mistral: "mistral-medium-latest", gemini: "gemini-2.5-flash" }.each do |provider, name|
      expected = RubyLLM.models.find(name, provider:).cost_for(RubyLLM::Tokens.new(input: 200, cache_read: 1_000, output: 30)).total
      assert_operator expected, :>, 0
      base_url = Ai::Preset.fetch(provider).fields["base_url"]

      [ provider, nil ].each do |preset|
        assert_in_delta expected, cost_on(ai_model(name:, endpoint: ai_endpoint(name: "eu", preset:, base_url:))), 1e-9, "#{name}, preset #{preset.inspect}"
      end
    end
  end

  test "the amount a provider reports wins over the model's prices" do
    endpoint = ai_endpoint(name: "router", preset: :openrouter, base_url: "https://openrouter.ai/api/v1")
    model = ai_model(name: "some/model", endpoint:, prices: { input: 10, output: 100 })

    assert_in_delta 0.42, cost_on(model, reply: OK.merge(usage: OK[:usage].merge(cost: 0.42))), 1e-9
  end

  test "a call on a household's own key is recorded as the household's spend" do
    stub_request(:post, URL).to_return(status: 200, body: OK.to_json, headers: json)
    operator = @family.llm_usages.find_by(call_id: run_call(feature: :bill_setup))

    use_family_key
    own = @family.llm_usages.find_by(call_id: run_call(feature: :bill_setup))

    assert_not operator.family_key
    assert own.family_key
    assert_family_key_sent
  end

  test "a household's own model is priced at its own prices" do
    stub_request(:post, URL).to_return(status: 200, body: OK.to_json, headers: json)
    credential = @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "family-key")
    own = credential.ai_family_models.create!(name: "gpt-4.1", capabilities: %w[structured_output], input_cost_per_mtok: 10, output_cost_per_mtok: 100)

    @model = own.to_config
    use_family_key
    row = @family.llm_usages.find_by(call_id: run_call(feature: :bill_setup))

    assert row.family_key
    assert_family_key_sent
    # Per million: 200 uncached input tokens at $10, 30 output tokens at $100, and 1,000 cached ones at
    # RubyLLM's $0.50, the rate the household left out.
    assert_in_delta (200 * 10 + 1_000 * 0.5 + 30 * 100) / 1_000_000.0, row.estimated_cost.to_f, 1e-9
  end

  test "a request the provider refused before running records zero — proof it wasn't billed" do
    stub_request(:post, URL).to_return(status: 401, body: { error: { message: "Invalid key" } }.to_json, headers: json)

    assert_raises(Ai::Error::Unauthorized) { run_call(feature: :categorize) }

    row = @family.llm_usages.where(family: @family).order(:created_at).last
    assert row.failed?
    assert_equal 0, row.prompt_tokens
    assert_equal 0, row.estimated_cost
    assert_nil row.metadata["tokens_unknown"]
  end

  test "a 5xx before any answer records zero too: RubyLLM 2.2 counts it as refused" do
    stub_request(:post, URL).to_return(status: 503, body: { error: { message: "busy" } }.to_json, headers: json)

    assert_raises(Ai::Error::Upstream) { run_call(feature: :bill_setup) }

    row = @family.llm_usages.where(family: @family, status: "failed").order(:created_at).last
    assert_equal 0, row.estimated_cost
    assert_nil row.metadata["tokens_unknown"]
  end

  test "a request lost after it was sent keeps its cost and tokens unknown: it may have been billed" do
    stub_request(:post, URL).to_raise(Net::ReadTimeout)

    assert_raises(Ai::Error::Timeout) { run_call(feature: :bill_setup) }

    row = @family.llm_usages.where(family: @family, status: "failed").order(:created_at).last
    assert_nil row.estimated_cost
    assert_equal true, row.metadata["tokens_unknown"]
  end

  test "the answering request's row records the answer's finish reason; the failed retry does not" do
    body = [ 200, { id: "c1", model: "gpt-4.1",
                    choices: [ { index: 0, message: { role: "assistant", content: '{"items":[]}' }, finish_reason: "stop" } ],
                    usage: { prompt_tokens: 100, completion_tokens: 5, total_tokens: 105 } } ]
    stub_request(:post, URL).to_return({ status: 503, body: { error: { message: "busy" } }.to_json, headers: json },
                                       { status: body[0], body: body[1].to_json, headers: json })

    request = Ai::Transport::Base::Request.new(feature: :bill_setup, model: @model, family: @family,
                                               instructions: "List the items.", input: "a, b",
                                               schema: { type: "object", properties: { items: { type: "array", items: { type: "string" } } },
                                                        required: %w[items], additionalProperties: false },
                                               schema_name: "items_schema")
    Ai::Transport.for(@endpoint).generate(request)

    rows = @family.llm_usages.where(operation: "bill_setup").order(:created_at)
    assert_equal %w[failed succeeded], rows.map(&:status)
    assert_nil rows.first.finish_reason
    assert_equal "stop", rows.second.finish_reason
  end

  test "a failed call's rows get the error class and scrubbed message from its .ai event" do
    stub_request(:post, URL).to_return(status: 401, body: { error: { message: "Invalid key test-key" } }.to_json, headers: json)

    call_id = nil
    assert_raises(Ai::Error::Unauthorized) { call_id = run_call(feature: :categorize) }

    row = @family.llm_usages.find_by!(call_id: LlmUsage.where(family: @family).order(:created_at).last.call_id)
    assert row.failed?
    assert_equal "Ai::Error::Unauthorized", row.metadata["error_class"]
    assert_equal 401, row.metadata["http_status_code"]
    assert_not_includes row.metadata["error"], "test-key"
    assert_nil call_id
  end

  test "each failed retry keeps its own error, even when a later retry succeeds" do
    stub_request(:post, URL).to_return({ status: 503, body: { error: { message: "busy" } }.to_json, headers: json },
                                       { status: 429, body: { error: { message: "slow down" } }.to_json, headers: json },
                                       { status: 200, body: OK.to_json, headers: json })

    rows = @family.llm_usages.where(call_id: run_call(feature: :bill_setup)).order(:created_at)

    assert_equal %w[failed failed succeeded], rows.map(&:status)
    assert_equal [ [ "Ai::Error::Upstream", 503 ], [ "Ai::Error::RateLimited", 429 ] ],
                 rows.first(2).map { [ _1.metadata["error_class"], _1.metadata["http_status_code"] ] }
    assert_match "busy", rows.first.error_message
    assert_match "slow down", rows.second.error_message
    assert_nil rows.last.error_message
  end

  test "a request from a thread started inside the call still gets its error" do
    stub_request(:post, URL).to_return({ status: 503, body: { error: { message: "busy" } }.to_json, headers: json },
                                       { status: 200, body: OK.to_json, headers: json })

    call_id = Ai::CallContext.call(feature: :bill_setup, model: @model, family: @family, budget: 30) do |call|
      Thread.new do
        @transport.send(:instrument, "generate", model: @model, request: {}) do
          @transport.send(:attempt) { @transport.send(:probe_chat, @model) }
        end
      end.join
      call.call_id
    end

    failed = @family.llm_usages.find_by!(call_id:, status: "failed")
    assert_equal [ "Ai::Error::Upstream", 503 ], [ failed.metadata["error_class"], failed.metadata["http_status_code"] ]
  end

  test "a credential in a static header is scrubbed from the error, as the key is" do
    @endpoint = ai_endpoint(name: "gateway", extra_headers: { "X-Tenant-Key" => "tenant-opaque-123" })
    @model = ai_model(name: "gpt-4.1", endpoint: @endpoint)
    @transport = Ai::Transport.for(@endpoint)
    stub_request(:post, URL).to_return(status: 401, body: { error: { message: "unknown tenant tenant-opaque-123" } }.to_json, headers: json)

    error = assert_raises(Ai::Error::Unauthorized) { run_call(feature: :categorize) }

    assert_not_includes error.message, "tenant-opaque-123"
    assert_not_includes LlmUsage.where(family: @family).order(:created_at).last.error_message, "tenant-opaque-123"
  end

  test "requests outside a family's call write nothing: health probes, evals" do
    stub_request(:post, URL).to_return(status: 200, body: OK.to_json, headers: json)

    assert_no_difference -> { LlmUsage.count } do
      @transport.probe(@model, :chat) rescue Ai::Error::ModelMissing
      Ai::CallContext.call(feature: :eval, model: @model) { @transport.send(:probe_chat, @model) } rescue Ai::Error::ModelMissing
    end
  end

  test "a broken row never breaks the call" do
    stub_request(:post, URL).to_return(status: 200, body: OK.to_json, headers: json)
    LlmUsage.any_instance.stubs(:save!).raises(ActiveRecord::RecordInvalid)
    Rails.logger.expects(:error).with(includes("UsageSubscriber")).at_least_once

    assert_nothing_raised { run_call(feature: :bill_setup) }
  end

  private
    def json = { "Content-Type" => "application/json" }

    # The cost recorded for one call on `model`.
    def cost_on(model, reply: OK)
      url = "#{model.endpoint.base_url}/chat/completions"
      stub_request(:post, url).to_return(status: 200, body: reply.merge(model: model.name).to_json, headers: json)
      @model, @transport = model, Ai::Transport.for(model.endpoint)
      @family.llm_usages.find_by!(call_id: run_call(feature: :bill_setup)).estimated_cost
    end

    # The household's key in place of the server's, on the model and the requests.
    def use_family_key
      @model = @model.with(endpoint: @endpoint.with(api_key: "family-key"))
      @transport = Ai::Transport.for(@model.endpoint)
    end

    def assert_family_key_sent = assert_requested(:post, URL, headers: { "Authorization" => "Bearer family-key" })

    # A call as a generation makes it: a call context with the family, the transport's
    # retries, one .ai event.
    def run_call(feature:)
      Ai::CallContext.call(feature:, model: @model, family: @family, budget: 30) do |call|
        @transport.send(:instrument, "generate", model: @model, request: {}) do
          @transport.send(:attempt) { @transport.send(:probe_chat, @model) }
        end
        call.call_id
      end
    end
end
