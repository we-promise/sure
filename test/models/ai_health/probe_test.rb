require "test_helper"

class AiHealth::ProbeTest < ActiveSupport::TestCase
  ai_capsule!
  setup do
    @probe = AiHealth::Probe.new(run: true)
  end

  test "OpenAI LLM probe calls the models endpoint and verifies the configured model" do
    request = stub_request(:get, "https://api.openai.example.test/v1/models")
              .with(headers: { "Authorization" => "Bearer local-token" })
              .to_return(
                status: 200,
                headers: { "Content-Type" => "application/json" },
                body: { data: [ { id: "gpt-4.1" } ] }.to_json
              )

    result = @probe.llm(
      provider: :openai,
      endpoint: "https://api.openai.example.test/v1",
      access_token: "local-token",
      model: "gpt-4.1"
    )

    assert result.passing?
    assert result.checked_at
    assert_requested request
  end

  test "Ollama's `:latest` listing counts as the model it aliases; another tag doesn't" do
    stub_request(:get, "https://ollama.example.test/v1/models")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { data: [ { id: "llama3:latest" }, { id: "qwen3:8b" } ] }.to_json)

    probe = ->(model) { @probe.llm(provider: :openai, endpoint: "https://ollama.example.test/v1", access_token: "t", model:) }

    assert probe.call("llama3").passing?
    assert_equal "model_not_available", probe.call("qwen3").failure_code.to_s
  end

  test "a 200 whose body isn't JSON is an invalid response, not a refusal" do
    stub_request(:get, "https://api.openai.example.test/v1/models")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: "<html>login</html>")

    result = @probe.llm(provider: :openai, endpoint: "https://api.openai.example.test/v1", access_token: "t", model: "gpt-4.1")

    assert_equal "invalid_response", result.failure_code.to_s
  end

  test "a rejected key on the vector store is reported by name" do
    stub_request(:get, "https://api.openai.example.test/v1/vector_stores?limit=1")
      .to_return(status: 401, headers: { "Content-Type" => "application/json" }, body: { error: { message: "bad key" } }.to_json)

    result = @probe.openai_vector_store(endpoint: "https://api.openai.example.test/v1", access_token: "t")

    assert_equal [ "unauthorized", 401 ], [ result.failure_code.to_s, result.http_status ]
  end

  test "an unsupported provider is a failing result, not an exception" do
    result = @probe.llm(provider: :mistral, endpoint: "https://api.mistral.example.test/v1", access_token: "token", model: "small")

    assert result.failing?
    assert_equal "unsupported_provider", result.failure_code.to_s
    assert_not_requested :any, /mistral/
  end

  test "timeout honors AI_HEALTH_PROBE_TIMEOUT and falls back for missing or non-positive values" do
    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: "42") do
      assert_equal 42, AiHealth::Probe.timeout
    end

    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: nil) do
      assert_equal AiHealth::Probe::DEFAULT_TIMEOUT, AiHealth::Probe.timeout
    end

    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: "0") do
      assert_equal AiHealth::Probe::DEFAULT_TIMEOUT, AiHealth::Probe.timeout
    end

    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: "-3") do
      assert_equal AiHealth::Probe::DEFAULT_TIMEOUT, AiHealth::Probe.timeout
    end

    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: "not-a-number") do
      assert_equal AiHealth::Probe::DEFAULT_TIMEOUT, AiHealth::Probe.timeout
    end

    assert_equal AiHealth::Probe.timeout, @probe.send(:timeout)
  end

  test "timeout falls back to the self-hosting setting when AI_HEALTH_PROBE_TIMEOUT is unset" do
    Setting.stubs(:ai_health_probe_timeout).returns(30)

    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: nil) do
      assert_equal 30, AiHealth::Probe.timeout
    end

    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: "0") do
      assert_equal 30, AiHealth::Probe.timeout
    end

    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: "42") do
      assert_equal 42, AiHealth::Probe.timeout
    end

    Setting.stubs(:ai_health_probe_timeout).returns(0)
    ClimateControl.modify(AI_HEALTH_PROBE_TIMEOUT: nil) do
      assert_equal AiHealth::Probe::DEFAULT_TIMEOUT, AiHealth::Probe.timeout
    end
  end

  test "LLM probe reports a spent balance and a wrong key by name" do
    stub_request(:get, "https://llm.example.test/v1/models").to_return(
      { status: 429, headers: { "Content-Type" => "application/json" }, body: { error: { message: "no credits", code: "insufficient_quota" } }.to_json },
      { status: 401, headers: { "Content-Type" => "application/json" }, body: { error: { message: "Invalid API key" } }.to_json }
    )
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    spent = AiHealth::Probe.new(run: true).llm(provider: :openai, endpoint: "https://llm.example.test/v1", access_token: "t", model: "m")
    wrong = AiHealth::Probe.new(run: true).llm(provider: :openai, endpoint: "https://llm.example.test/v1", access_token: "t", model: "m")

    assert_equal [ :no_credit, 429 ], [ spent.failure_code, spent.http_status ]
    assert_equal [ :unauthorized, 401 ], [ wrong.failure_code, wrong.http_status ]
  end

  test "Anthropic LLM probe calls the models endpoint and verifies the configured model" do
    request = stub_request(:get, "https://api.anthropic.com/v1/models/claude-sonnet-4-6")
              .with(headers: { "X-Api-Key" => "anthropic-token" })
              .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                         body: { id: "claude-sonnet-4-6", type: "model", display_name: "Claude Sonnet 4.6", created_at: "2026-01-01T00:00:00Z" }.to_json)

    result = @probe.llm(
      provider: :anthropic,
      endpoint: "https://api.anthropic.com",
      access_token: "anthropic-token",
      model: "claude-sonnet-4-6"
    )

    assert result.passing?
    assert_requested request
  end

  test "an Anthropic lookup maps by status whatever the body, and a garbled 200 is invalid output" do
    url = "https://api.anthropic.com/v1/models/claude-sonnet-4-6"
    transport = Ai::Transport.for(Ai::Config::Endpoint.new(name: "anthropic", protocol: :anthropic, api_key: "anthropic-token"))
    model = Ai::Config::Model.new(endpoint: transport.endpoint, name: "claude-sonnet-4-6")
    {
      { status: 503, body: { error: "busy" }.to_json } => Ai::Error::Upstream,
      { status: 404, body: "<html>not here</html>" } => Ai::Error::Refused,
      { status: 200, body: "<html>sign in</html>" } => Ai::Error::InvalidOutput
    }.each do |response, error|
      stub_request(:get, url).to_return(**response, headers: { "Content-Type" => "application/json" })

      assert_raises(error, response.inspect) { transport.probe(model, :models) }
    end
  end

  test "PDF text-extraction probe sends the synthetic text layer through ReadPdf and validates its result" do
    requests = stub_ai(:extract_pdf, returns: probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION))

    result = @probe.pdf_text_extraction(provider: :openai, endpoint: "https://api.cloudflare.example.test/v1", access_token: "token",
                                        model: "text-model")

    assert result.passing?
    request = requests.sole
    assert_empty request.attachments
    assert_not_includes request.instructions, AiHealth::Probe::SyntheticPdf::INSTITUTION
    assert_includes request.input, AiHealth::Probe::SyntheticPdf::INSTITUTION
    assert_equal "text-model", request.model.name
    assert_nil request.model.max_output_tokens
  end

  test "a PDF probe asks for the output limit of the production extract_pdf route" do
    endpoint = Ai::Config::Endpoint.new(name: :openai, protocol: :compatible, base_url: "https://limit.example.test/v1", api_key: "limit-token")
    model = Ai::Config::Model.new(endpoint:, name: "limited-model", capabilities: %i[structured_output vision documents],
                                 max_output_tokens: 8192)
    config = AiTestHelper.build_ai_config([ model ], { extract_pdf: [ "openai/limited-model" ] }, vector_store_backend: :pgvector)
    requests = stub_ai(:extract_pdf, returns: probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION))

    result = Ai::Config.with(config) do
      @probe.pdf_text_extraction(provider: :openai, endpoint: "https://limit.example.test/v1", access_token: "limit-token",
                                 model: "limited-model")
    end

    assert result.passing?
    # The transport reads the limit from the model; Request#max_tokens is only for callers
    # that override it, so the probe's synthetic model must carry the production limit.
    assert_equal 8192, requests.sole.model.max_output_tokens
  end

  test "PDF probes honor production budgets when the provider URL uses its default" do
    { openai: [ :compatible, "https://api.openai.com/v1" ], anthropic: [ :anthropic, "https://api.anthropic.com" ] }.each do |provider, (protocol, url)|
      endpoint = Ai::Config::Endpoint.new(name: provider, protocol:, api_key: "token")
      model = Ai::Config::Model.new(endpoint:, name: "default-url-model", capabilities: %i[structured_output vision documents], max_output_tokens: 8192)
      config = AiTestHelper.build_ai_config([ model ], { extract_pdf: [ "#{provider}/default-url-model" ] }, vector_store_backend: :pgvector)
      requests = stub_ai(:extract_pdf, returns: probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION))

      result = Ai::Config.with(config) do
        @probe.pdf_text_extraction(provider:, endpoint: url, access_token: "token", model: model.name)
      end

      assert result.passing?
      assert_equal 8192, requests.sole.model.max_output_tokens
    end
  end

  test "stored PDF results are specific to the production output budget" do
    endpoint = Ai::Config::Endpoint.new(name: :openai, protocol: :compatible, base_url: "https://limit.example.test/v1", api_key: "token")
    model = Ai::Config::Model.new(endpoint:, name: "budget-model", capabilities: %i[structured_output vision documents])
    arguments = { provider: :openai, endpoint: endpoint.base_url, access_token: "token", model: model.name }
    stub_ai(:extract_pdf, returns: probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION))

    [ nil, 512 ].each do |limit|
      configured_model = model.with(max_output_tokens: limit)
      config = AiTestHelper.build_ai_config([ configured_model ], { extract_pdf: [ "openai/budget-model" ] }, vector_store_backend: :pgvector)
      Ai::Config.with(config) do
        assert AiHealth::Probe.new.pdf_text_extraction(**arguments).not_checked?
        worker = AiHealth::Probe.new(run: true)
        assert worker.pdf_text_extraction(**arguments).passing?
        worker.store!
        assert AiHealth::Probe.new.pdf_text_extraction(**arguments).passing?
      end
    end
  end

  test "a configured PDF route without an output cap keeps the provider default" do
    endpoint = Ai::Config::Endpoint.new(name: :openai, protocol: :compatible, base_url: "https://limit.example.test/v1", api_key: "token")
    model = Ai::Config::Model.new(endpoint:, name: "uncapped-model", capabilities: %i[structured_output vision documents])
    config = AiTestHelper.build_ai_config([ model ], { extract_pdf: [ "openai/uncapped-model" ] }, vector_store_backend: :pgvector)
    requests = stub_ai(:extract_pdf, returns: probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION))

    result = Ai::Config.with(config) do
      @probe.pdf_text_extraction(provider: :openai, endpoint: endpoint.base_url, access_token: "token", model: model.name)
    end

    assert result.passing?
    assert_nil requests.sole.model.max_output_tokens
  end

  test "PDF probes explain exhausted output budgets instead of reporting invalid JSON" do
    stub_ai(:extract_pdf, raises: Ai::Error::OutputCut.new("the answer stopped at the output limit"))
    DocumentFile::PageImages.stubs(:render).returns([ "png" ])
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    %i[pdf_text_extraction pdf_vision_processing].each do |check|
      result = @probe.public_send(check, provider: :openai, endpoint: "https://limit.example.test/v1", access_token: "token", model: "gemma")

      assert result.failing?
      assert_equal :output_limit, result.failure_code
      %i[en de].each do |locale|
        assert I18n.exists?("admin.system_health.show.ai.failure_codes.output_limit", locale, fallback: false)
      end
    end
  end

  test "a truncated PDF HTTP response reports the output limit even when its JSON parses" do
    endpoint = "https://truncated.example.test/v1"
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    [ '{"document_type":', probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION).to_json ].each do |content|
      stub_request(:post, "#{endpoint}/chat/completions").to_return(
        status: 200, headers: { "Content-Type" => "application/json" },
        body: { id: "c1", model: "gemma", choices: [ { index: 0, finish_reason: "length",
                message: { role: "assistant", content: } } ], usage: { prompt_tokens: 100, completion_tokens: 2048 } }.to_json
      )

      result = @probe.pdf_text_extraction(provider: :openai, endpoint:, access_token: "token", model: "gemma")

      assert_equal :output_limit, result.failure_code
    end
  end

  test "a PDF probe of another server does not invent an output limit" do
    endpoint = Ai::Config::Endpoint.new(name: :openai, protocol: :compatible, base_url: "https://limit.example.test/v1", api_key: "limit-token")
    model = Ai::Config::Model.new(endpoint:, name: "limited-model", capabilities: %i[structured_output vision documents],
                                 max_output_tokens: 8192)
    config = AiTestHelper.build_ai_config([ model ], { extract_pdf: [ "openai/limited-model" ] }, vector_store_backend: :pgvector)
    requests = stub_ai(:extract_pdf, returns: probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION))

    Ai::Config.with(config) do
      @probe.pdf_text_extraction(provider: :openai, endpoint: "https://adhoc.example.test/v1", access_token: "other-token",
                                 model: "limited-model")
    end

    assert_nil requests.sole.model.max_output_tokens
  end

  test "PDF vision probe sends the page as an image on a compatible server" do
    skip "pdftoppm isn't installed (poppler-utils)" unless system("pdftoppm", "-v", out: File::NULL, err: File::NULL)
    # The probe's 5 s limit covers a real pdftoppm render, which a busy parallel suite can outlast.
    AiHealth::Probe.stubs(:timeout).returns(60)
    requests = stub_ai(:extract_pdf, returns: probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION))

    result = @probe.pdf_vision_processing(provider: :openai, endpoint: "https://api.cloudflare.example.test/v1", access_token: "token",
                                          model: "vision-model")

    assert result.passing?, "probe failed: #{result.failure_code}"
    assert_equal [ "image/png" ], requests.sole.attachments.map(&:content_type)
  end

  test "PDF processing probes require the expected institution in the standard result fields" do
    stub_ai(:extract_pdf, returns: probe_answer("Another Bank"))
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.pdf_text_extraction(provider: :openai, endpoint: "https://api.cloudflare.example.test/v1", access_token: "token",
                                        model: "text-model")

    assert result.failing?
    assert_equal :invalid_response, result.failure_code
  end

  test "PDF vision probe sends the synthetic PDF itself to Anthropic" do
    requests = stub_ai(:extract_pdf, returns: probe_answer(AiHealth::Probe::SyntheticPdf::INSTITUTION))

    result = @probe.pdf_vision_processing(provider: :anthropic, endpoint: "https://api.anthropic.com", access_token: "token",
                                          model: "claude-sonnet-4-6")

    assert result.passing?
    attachment = requests.sole.attachments.sole
    assert attachment.pdf?
    assert_equal AiHealth::Probe::SyntheticPdf.bytes, attachment.data
  end

  test "failed LLM probe writes a system-wide debug entry and Rails log without secrets" do
    models = stub(list: { "data" => [ { "id" => "another-model" } ] })
    Ai::Transport::Http.stubs(:openai_client).returns(stub(models: models))
    endpoint = URI::HTTP.build(
      userinfo: "operator:uri-secret",
      host: "ollama",
      port: 11_434,
      path: "/v1",
      query: "api_key=query-secret"
    ).to_s
    Rails.logger.expects(:error).with do |message|
      message.include?("AI health llm liveness probe failed") &&
        !message.include?("secret-token") &&
        !message.include?("uri-secret") &&
        !message.include?("query-secret")
    end

    assert_difference -> { DebugLogEntry.where(category: "ai_health").count }, 1 do
      @result = @probe.llm(
        provider: :openai,
        endpoint: endpoint,
        access_token: "secret-token",
        model: "missing-model"
      )
    end

    assert @result.failing?
    assert_equal :model_not_available, @result.failure_code

    entry = DebugLogEntry.where(category: "ai_health")
                         .where("metadata ->> 'model' = ?", "missing-model")
                         .order(:id)
                         .last
    assert_equal "error", entry.level
    assert_equal "AiHealth::Probe", entry.source
    assert_equal "openai", entry.provider_key
    assert_nil entry.family
    assert_nil entry.account
    assert_equal "http://ollama:11434/v1", entry.metadata.fetch("endpoint")
    assert_equal "model_not_available", entry.metadata.fetch("failure_code")
    assert_equal WorkerAiHealth.current_process_identity, entry.metadata.fetch("process_identity")
    assert_no_match(/secret-token|uri-secret|query-secret/, entry.metadata.to_json)
  end

  test "hosted vector-store probe calls the non-destructive list endpoint" do
    request = stub_request(:get, "https://api.openai.example.test/v1/vector_stores")
              .with(query: { limit: 1 }, headers: { "Authorization" => "Bearer token" })
              .to_return(
                status: 200,
                headers: { "Content-Type" => "application/json" },
                body: { data: [] }.to_json
              )

    result = @probe.openai_vector_store(
      endpoint: "https://api.openai.example.test/v1",
      access_token: "token"
    )

    assert result.passing?
    assert_requested request
  end

  test "pgvector probe verifies the extension, table, and a real query" do
    connection = mock("connection")
    connection.expects(:extension_enabled?).with("vector").returns(true)
    connection.expects(:table_exists?).with("vector_store_chunks").returns(true)
    connection.expects(:quote_table_name).with("vector_store_chunks").returns(%("vector_store_chunks"))
    connection.expects(:select_value).with('SELECT 1 FROM "vector_store_chunks" LIMIT 1').returns(nil)

    assert @probe.pgvector(connection: connection).passing?
  end

  test "embedding probe sends a small request and verifies dimensions" do
    request = stub_request(:post, "http://ollama.example.test:11434/v1/embeddings")
              .with(
                body: hash_including(model: "nomic-embed-text", input: Ai::Transport::Base::PROBE_EMBEDDING_INPUT)
              )
              .to_return(
                status: 200,
                headers: { "Content-Type" => "application/json" },
                body: { data: [ { embedding: [ 0.1, 0.2, 0.3 ] } ], model: "nomic-embed-text", usage: { prompt_tokens: 4, total_tokens: 4 } }.to_json
              )

    result = @probe.embedding(
      endpoint: "http://ollama.example.test:11434/v1",
      access_token: nil,
      model: "nomic-embed-text",
      dimensions: 3
    )

    assert result.passing?
    assert_requested request
    assert_not_requested(:post, "http://ollama.example.test:11434/v1/embeddings") { _1.headers.key?("Authorization") }
  end

  test "embedding probe sends the embedding token as a bearer token" do
    request = stub_request(:post, "http://ollama.example.test:11434/v1/embeddings")
              .with(headers: { "Authorization" => "Bearer emb-token" })
              .to_return(
                status: 200, headers: { "Content-Type" => "application/json" },
                body: { data: [ { embedding: [ 0.1, 0.2, 0.3 ] } ], model: "nomic-embed-text", usage: { prompt_tokens: 4, total_tokens: 4 } }.to_json
              )

    result = @probe.embedding(endpoint: "http://ollama.example.test:11434/v1", access_token: "emb-token", model: "nomic-embed-text", dimensions: 3)

    assert result.passing?
    assert_requested request
  end

  test "embedding probe posts to the base URL as given, as VectorStore::Embeddable does" do
    request = stub_request(:post, "http://gateway.example.test/api/embeddings").to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { data: [ { embedding: [ 0.1, 0.2, 0.3 ] } ], model: "nomic-embed-text", usage: { prompt_tokens: 4, total_tokens: 4 } }.to_json
    )

    result = @probe.embedding(endpoint: "http://gateway.example.test/api", access_token: nil, model: "nomic-embed-text", dimensions: 3)

    assert result.passing?
    assert_requested request
  end

  test "embedding probe fails on a vector with a component that isn't a finite number" do
    stub_request(:post, "http://ollama:11434/v1/embeddings").to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { data: [ { embedding: [ 0.1, nil, 0.3 ] } ], model: "nomic-embed-text", usage: { prompt_tokens: 4, total_tokens: 4 } }.to_json
    )
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.embedding(endpoint: "http://ollama:11434/v1", access_token: nil, model: "nomic-embed-text", dimensions: 3)

    assert result.failing?
    assert_equal :invalid_response, result.failure_code
  end

  test "embedding probe fails when returned dimensions do not match configuration" do
    stub_request(:post, "http://ollama:11434/v1/embeddings").to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { data: [ { embedding: [ 0.1, 0.2 ] } ], model: "nomic-embed-text", usage: { prompt_tokens: 4, total_tokens: 4 } }.to_json
    )
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.embedding(
      endpoint: "http://ollama:11434/v1",
      access_token: nil,
      model: "nomic-embed-text",
      dimensions: 3
    )

    assert result.failing?
    assert_equal :dimensions_mismatch, result.failure_code
  end

  test "function-calling probe sends the assistant's tools payload and passes when the model calls one" do
    endpoint = "https://openrouter.example.test/api/v1"
    request = stub_request(:post, "#{endpoint}/chat/completions")
              .with { |req|
                body = JSON.parse(req.body)
                tool = body.dig("tools", 0, "function")

                body["model"] == "tools-model" &&
                  body.dig("messages", 0, "content") == Ai::Transport::Base::PROBE_TOOL_PROMPT &&
                  tool["name"] == Ai::Transport::Base::PROBE_TOOL_NAME &&
                  tool["strict"] == true &&
                  tool["parameters"] == Ai::Transport::Base::PROBE_TOOL_SCHEMA.deep_stringify_keys
              }
              .to_return(
                status: 200,
                headers: { "Content-Type" => "application/json" },
                body: {
                  id: "chatcmpl-1",
                  model: "tools-model",
                  choices: [
                    {
                      index: 0,
                      finish_reason: "tool_calls",
                      message: {
                        role: "assistant",
                        tool_calls: [
                          { id: "call_1", type: "function", function: { name: "sure_health_check", arguments: '{"status":"ok"}' } }
                        ]
                      }
                    }
                  ]
                }.to_json
              )

    result = @probe.function_calling(
      provider: :openai,
      endpoint: endpoint,
      access_token: "token",
      model: "tools-model"
    )

    assert result.passing?
    assert_requested request
  end

  test "function-calling probe fails when the model answers without calling the tool" do
    endpoint = "https://openrouter.example.test/api/v1"
    stub_request(:post, "#{endpoint}/chat/completions").to_return(
      status: 200,
      headers: { "Content-Type" => "application/json" },
      body: { choices: [ { message: { content: "ok" } } ] }.to_json
    )
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.function_calling(
      provider: :openai,
      endpoint: endpoint,
      access_token: "token",
      model: "chat-only-model"
    )

    assert result.failing?
    assert_equal :no_tool_call, result.failure_code
  end

  test "function-calling probe confirms a refusal by re-asking without the tools" do
    endpoint = "https://openrouter.example.test/api/v1"
    stub_tools_request(endpoint).to_return(
      status: 404,
      headers: { "Content-Type" => "application/json" },
      body: { error: { message: "No endpoints found that support tool use." } }.to_json
    )
    control = stub_control_request(endpoint).to_return(
      status: 200,
      headers: { "Content-Type" => "application/json" },
      body: { choices: [ { message: { content: "ok" } } ] }.to_json
    )
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.function_calling(
      provider: :openai,
      endpoint: endpoint,
      access_token: "token",
      model: "tngtech/deepseek-r1t2-chimera:free"
    )

    assert result.failing?
    assert_equal :tools_refused, result.failure_code
    assert_requested control
  end

  test "function-calling probe does not blame the tools for a client error the request gets either way" do
    endpoint = "https://models.example.test/v1"
    stub_tools_request(endpoint).to_return(status: 422, body: "{}", headers: { "Content-Type" => "application/json" })
    control = stub_control_request(endpoint).to_return(
      status: 422,
      body: "{}",
      headers: { "Content-Type" => "application/json" }
    )
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.function_calling(
      provider: :openai,
      endpoint: endpoint,
      access_token: "token",
      model: "picky-model"
    )

    assert result.failing?
    assert_equal :request_failed, result.failure_code
    assert_equal 422, result.http_status
    assert_requested control
  end

  test "function-calling probe does not re-ask when the service said not now" do
    endpoint = "https://models.example.test/v1"
    stub_tools_request(endpoint).to_return(status: 429, body: "{}", headers: { "Content-Type" => "application/json" })
    control = stub_control_request(endpoint)
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.function_calling(
      provider: :openai,
      endpoint: endpoint,
      access_token: "token",
      model: "busy-model"
    )

    assert result.failing?
    assert_equal :request_failed, result.failure_code
    assert_equal 429, result.http_status
    assert_not_requested control
  end

  test "function-calling probe uses the responses endpoint when the assistant would" do
    request = stub_request(:post, "https://api.openai.example.test/v1/responses")
              .with { |req|
                tool = JSON.parse(req.body).dig("tools", 0)

                tool["type"] == "function" && tool["name"] == Ai::Transport::Base::PROBE_TOOL_NAME && tool["strict"] == true
              }
              .to_return(
                status: 200,
                headers: { "Content-Type" => "application/json" },
                body: { id: "resp_1", model: "gpt-4.1", status: "completed",
                        output: [ { type: "function_call", id: "fc_1", call_id: "call_1", name: "sure_health_check", arguments: '{"status":"ok"}' } ] }.to_json
              )

    result = @probe.function_calling(
      provider: :openai,
      endpoint: "https://api.openai.example.test/v1",
      access_token: "token",
      model: "gpt-4.1",
      use_responses_endpoint: true
    )

    assert result.passing?
    assert_requested request
  end

  test "function-calling probe reads an Anthropic tool_use block" do
    request = stub_request(:post, "https://api.anthropic.com/v1/messages")
              .with { |req| JSON.parse(req.body).dig("tools", 0, "input_schema") == Ai::Transport::Base::PROBE_TOOL_SCHEMA.deep_stringify_keys }
              .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {
                id: "msg_1", type: "message", role: "assistant", model: "claude-sonnet-4-6", stop_reason: "tool_use",
                content: [ { type: "tool_use", id: "toolu_1", name: "sure_health_check", input: { status: "ok" } } ],
                usage: { input_tokens: 20, output_tokens: 10 }
              }.to_json)

    result = @probe.function_calling(
      provider: :anthropic,
      endpoint: "https://api.anthropic.com",
      access_token: "token",
      model: "claude-sonnet-4-6"
    )

    assert result.passing?
    assert_requested request
  end

  test "probes build no clients of their own" do
    source = Rails.root.join("app/models/ai_health/probe.rb").read

    assert_no_match(/(OpenAI::Client|Anthropic::Client|Faraday)\.new\b/, source)
  end

  test "the PDF vision probe reports a missing renderer as such, not as a failed request" do
    DocumentFile::PageImages.stubs(:render).raises(DocumentFile::Error.new("pdftoppm is not installed (poppler-utils)", code: :missing_binary))
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.pdf_vision_processing(provider: :openai, endpoint: "https://api.cloudflare.example.test/v1", access_token: "token",
                                          model: "vision-model")

    assert result.failing?
    assert_equal :missing_binary, result.failure_code
    assert I18n.exists?("admin.system_health.show.ai.failure_codes.#{result.failure_code}", :en), "System health has no text for the reason"
  end

  test "the PDF vision probe reports a renderer that fails as such, and logs what it did" do
    Rails.logger.stubs(:error)
    { failed: "pdftoppm failed (exit 1)", blank_page: "pdftoppm rendered page 1 as 1x1", timeout: "pdftoppm took longer than 30s" }.each do |code, message|
      DocumentFile::PageImages.stubs(:render).raises(DocumentFile::Error.new(message, code:))
      DebugLogEntry.expects(:capture).with { |entry| entry[:metadata][:renderer_error] == "#{code}: #{message}" }

      result = @probe.pdf_vision_processing(provider: :openai, endpoint: "https://api.cloudflare.example.test/v1", access_token: "token",
                                            model: "vision-model-#{code}")

      assert_equal :render_failed, result.failure_code
    end
    %i[en de].each { |locale| assert I18n.exists?("admin.system_health.show.ai.failure_codes.render_failed", locale, fallback: false) }
  end

  test "the PDF vision probe reports a model that takes no images as such, not as a failed request" do
    DocumentFile::PageImages.stubs(:render).returns([ "png" ])
    stub_ai(:extract_pdf, raises: Ai::Error::UnsupportedInput.new("image input is not supported", status: 500))
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)

    result = @probe.pdf_vision_processing(provider: :openai, endpoint: "https://api.cloudflare.example.test/v1", access_token: "token",
                                          model: "text-model")

    assert_equal :images_refused, result.failure_code
  end

  test "a PDF probe neither skips nor marks down production's routes" do
    stub_ai(:extract_pdf, raises: Ai::Error::Timeout.new("slow"))
    Rails.logger.stubs(:error)
    DebugLogEntry.stubs(:capture)
    Ai::DownMarks.expects(:mark).never
    Ai::DownMarks.expects(:state).never

    @probe.pdf_text_extraction(provider: :openai, endpoint: "https://api.cloudflare.example.test/v1", access_token: "token",
                               model: "text-model")
  end

  test "a worker's results reach the page through Ai::SharedState once stored, and the page never probes" do
    request = stub_request(:get, "https://api.openai.example.test/v1/models")
              .to_return(status: 402, headers: { "Content-Type" => "application/json" }, body: { error: { message: "no credit" } }.to_json)
    arguments = { provider: :openai, endpoint: "https://api.openai.example.test/v1", access_token: "token", model: "gpt-4.1" }
    Rails.logger.stubs(:error)

    worker = AiHealth::Probe.new(run: true)
    probed = worker.llm(**arguments)
    assert AiHealth::Probe.new.llm(**arguments).not_checked?, "nothing is stored until the run ends"
    worker.store!
    page = AiHealth::Probe.new.llm(**arguments)

    assert_equal [ :failing, :no_credit, 402 ], [ page.status, page.failure_code, page.http_status ]
    assert_in_delta probed.checked_at, page.checked_at, 0.001
    assert_requested request, times: 1
  end

  test "with nothing stored, a stored-only probe is not checked and makes no request" do
    result = AiHealth::Probe.new.llm(provider: :openai, endpoint: "https://api.openai.example.test/v1",
                                                        access_token: "token", model: "gpt-4.1")

    assert result.not_checked?
    assert_not_requested :any, /.*/
  end

  test "a stored-only probe whose store fails is not checked, and says why in the debug log" do
    Ai::SharedState.stubs(:read).raises(RedisClient::CannotConnectError)

    assert_difference -> { DebugLogEntry.where(category: "ai_health", level: "warn").count }, 1 do
      assert AiHealth::Probe.new.pgvector.not_checked?
    end
  end

  private
    def stub_tools_request(endpoint)
      stub_request(:post, "#{endpoint}/chat/completions").with { |request| JSON.parse(request.body).key?("tools") }
    end

    def stub_control_request(endpoint)
      stub_request(:post, "#{endpoint}/chat/completions").with { |request| !JSON.parse(request.body).key?("tools") }
    end

    def probe_answer(institution)
      { document_type: "bank_statement", summary: "A synthetic bank statement containing no customer data.",
        extracted_data: { institution_name: institution } }
    end
end
