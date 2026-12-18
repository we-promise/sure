require "test_helper"

class Eval::Langfuse::ExperimentRunnerTest < ActiveSupport::TestCase
  setup do
    @dataset = Eval::Dataset.create!(
      name: "test_exp_#{SecureRandom.hex(4)}",
      eval_type: "categorization",
      version: "1.0"
    )
    @client = stub("langfuse_client")
  end

  def runner(provider:, model:, provider_config: {})
    Eval::Langfuse::ExperimentRunner.new(
      @dataset,
      model: model,
      provider: provider,
      client: @client,
      provider_config: provider_config
    )
  end

  test "a chat run with no user in the database fails once, before its items" do
    @dataset.update!(eval_type: "chat")
    User.stubs(:order).returns(User.none)

    error = assert_raises(ArgumentError) { runner(provider: "openai", model: "gpt-4.1").send(:process_items, [ {}, {} ]) }
    assert_match "needs a user", error.message
  end

  test "rejects an eval type it can't run before contacting Langfuse" do
    @dataset.update!(eval_type: "merchant_enhancement")
    @client.expects(:get_dataset).never
    @client.expects(:create_dataset).never

    error = assert_raises(ArgumentError) { runner(provider: "openai", model: "gpt-4.1") }
    assert_match "merchant_enhancement", error.message
  end

  test "admits every eval type it has a batch processor for" do
    %w[categorization merchant_detection chat].each do |eval_type|
      @dataset.update!(eval_type: eval_type)
      assert_nothing_raised { runner(provider: "openai", model: "gpt-4.1") }
    end
  end

  test "reads provider config written with string keys" do
    # Regression: this class read provider_config with symbol keys while every
    # other spelling of the same config is string-keyed (Eval::Run#provider_config
    # is jsonb). A string-keyed caller silently fell through to ENV/Setting.
    Provider::Openai.expects(:new).with(
      "string-key-token",
      has_entries(uri_base: "https://example.test/v1", model: "gpt-4.1")
    ).returns(stub(supports_responses_endpoint?: false))

    runner(
      provider: "openai",
      model: "gpt-4.1",
      provider_config: { "access_token" => "string-key-token", "uri_base" => "https://example.test/v1" }
    ).send(:build_provider)
  end

  test "still reads provider config written with symbol keys" do
    use_no_ai   # an installed OpenAI endpoint would take the blank URL
    Ai::LegacyEnvConfig.stubs(:openai_uri_base).returns(nil)   # the host's OPENAI_URI_BASE would fill in the blank one
    Provider::Openai.expects(:new).with(
      "symbol-key-token",
      has_entries(uri_base: nil, model: "gpt-4.1")
    ).returns(stub(supports_responses_endpoint?: false))

    runner(
      provider: "openai",
      model: "gpt-4.1",
      provider_config: { access_token: "symbol-key-token", uri_base: nil }
    ).send(:build_provider)
  end

  test "builds a jev client on the judgement" do
    # TypeSafe's own endpoint, named so a host's JEV_ENDPOINT (a self-hosted, uncalibrated Jev) can't change the answer.
    config = { "api_key" => "test-key", "endpoint" => Ai::LegacyEnvConfig::Jev::DEFAULT_ENDPOINT }
    built = runner(provider: "jev", model: "jev-latest", provider_config: config).send(:build_provider)

    assert_instance_of Eval::GenerationClient, built
    route = built.ai_config(:categorize).routes_for(:categorize).sole
    assert route.judge?
    assert route.model.capable?(:calibrated_confidence)
  end

  test "passes jev endpoint and concurrency through from provider config" do
    built = runner(
      provider: "jev",
      model: "jev-latest",
      provider_config: { "api_key" => "test-key", "endpoint" => "http://jev:8080/v1/systemone", "concurrency" => 4 }
    ).send(:build_provider)

    endpoint = built.ai_config(:categorize).routes_for(:categorize).sole.endpoint
    assert_equal [ "http://jev:8080", 4, :jev_local ], [ endpoint.base_url, endpoint.parallel_requests, endpoint.preset ]
  end

  test "raises when jev has no api key configured, or an endpoint RubyLLM can't reach" do
    Ai::LegacyEnvConfig::Jev.stubs(:api_key).returns(nil)

    error = assert_raises(Eval::ProviderFactory::Error) do
      runner(provider: "jev", model: "jev-latest").send(:build_provider)
    end
    assert_match(/Jev API key not configured/, error.message)

    error = assert_raises(Eval::ProviderFactory::Error) do
      runner(provider: "jev", model: "~typesafe/jev-latest",
             provider_config: { "api_key" => "test-key", "endpoint" => "https://gw.example.test/v1/jev" }).send(:build_provider)
    end
    assert_match(/not supported/, error.message)
  end

  test "a jev run on another endpoint without its own key is refused, so the installed key never reaches it" do
    Ai::LegacyEnvConfig::Jev.stubs(:api_key).returns("installed-key")
    Ai::LegacyEnvConfig::Jev.stubs(:effective_endpoint).returns(Ai::LegacyEnvConfig::Jev::DEFAULT_ENDPOINT)

    error = assert_raises(Eval::ProviderFactory::Error) do
      runner(provider: "jev", model: "jev-latest", provider_config: { "endpoint" => "https://other.example.test/v1/systemone" }).send(:build_provider)
    end
    assert_match(/Jev API key not configured/, error.message)

    built = runner(provider: "jev", model: "jev-latest").send(:build_provider)
    assert_equal "installed-key", built.ai_config(:categorize).routes_for(:categorize).sole.endpoint.api_key
  end

  test "rejects an unknown provider" do
    error = assert_raises(Eval::ProviderFactory::Error) do
      runner(provider: "nonesuch", model: "x").send(:build_provider)
    end

    assert_match(/Unsupported provider: nonesuch/, error.message)
  end

  test "honors a json_mode written with string keys" do
    items = [ { "expectedOutput" => { "category_name" => "Food & Drink" } } ]

    effective = runner(
      provider: "openai",
      model: "gpt-4.1",
      provider_config: { "json_mode" => "strict" }
    ).send(:json_mode_for_batch, items)

    assert_equal "strict", effective
  end
end
