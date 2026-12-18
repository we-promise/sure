require "test_helper"

# `generate` against real providers: replayed from cassettes under
# test/vcr_cassettes/ai/<preset>/, recorded with RECORD_CASSETTES=1 and the keys in ENV, or run
# live with AI_LIVE=1 (the `ai-live` label). A test with no cassette and no key is skipped,
# saying so, so a fresh checkout stays green.
#
# Anthropic's three models check that every current Claude model, the ones that refuse a
# forced tool included, accepts native structured output.
class AiGenerateLiveTest < ActiveSupport::TestCase
  ai_capsule!
  ROUTES = {
    "openai/gpt-4.1-mini" => { key: "OPENAI_ACCESS_TOKEN", protocol: :compatible, preset: :openai, responses_api: true },
    "anthropic/claude-haiku-4-5" => { key: "ANTHROPIC_API_KEY", protocol: :anthropic },
    "anthropic/claude-sonnet-5-5" => { key: "ANTHROPIC_API_KEY", protocol: :anthropic },
    "anthropic/claude-opus-5-5" => { key: "ANTHROPIC_API_KEY", protocol: :anthropic },
    "llama_cpp/qwen3.6-35b-a3b-mtp" => { key: "LLAMA_CPP_API_KEY", protocol: :compatible, json_mode: :auto,
                                         base_url: AiTestHelper::LLAMA_CPP_URL, location: :local },
    # Kilo is an OpenAI-compatible gateway: the ~ prefix selects the latest model in the
    # family, which is what these aliases resolve to upstream. Kilo proxies the Responses
    # API too, so these go through the same strict path as the OpenAI preset.
    "kilo/~openai/gpt-luna-latest" => { key: "KILO_API_KEY", protocol: :compatible, preset: :openai, responses_api: true,
                                         base_url: ENV.fetch("KILO_BASE_URL", "https://api.kilo.ai/api/gateway"),
                                         extra_headers: { "X-KiloCode-OrganizationId" => ENV.fetch("KILO_ORG_ID", "") } },
    "kilo/~anthropic/claude-haiku-latest" => { key: "KILO_API_KEY", protocol: :compatible, preset: :openai, responses_api: true,
                                                base_url: ENV.fetch("KILO_BASE_URL", "https://api.kilo.ai/api/gateway"),
                                                extra_headers: { "X-KiloCode-OrganizationId" => ENV.fetch("KILO_ORG_ID", "") } },
    # Kilo's free router, which answers without a key; the release run (ai-e2e.yml) runs only
    # this and Jev. Chat completions with auto JSON mode, as a self-hoster's custom URL gets. It
    # routes to reasoning models, which spend 1024 tokens thinking.
    "kilo/kilo-auto/free" => { key: nil, api_key: "anonymous", protocol: :compatible, json_mode: :auto, max_output_tokens: 8192,
                               base_url: ENV.fetch("KILO_BASE_URL", "https://api.kilo.ai/api/gateway"),
                               extra_headers: { "X-KiloCode-OrganizationId" => ENV.fetch("KILO_ORG_ID", "") } },
    # Vercel's AI Gateway, which serves the `ai-live` label's inference (its key is the
    # repository's OPENAI_ACCESS_TOKEN secret): chat completions, as a self-hoster's custom URL
    # gets.
    "vercel/openai/gpt-4.1-mini" => { key: "AI_GATEWAY_API_KEY", protocol: :compatible, json_mode: :auto,
                                      base_url: ENV.fetch("AI_GATEWAY_BASE_URL", "https://ai-gateway.vercel.sh/v1") },
    # OpenRouter free tiers, same Stripe-style gateway; auto JSON mode since free-model
    # support for strict json_schema is unknown until the run.
    "openrouter/cohere/north-mini-code:free" => { key: "OPENROUTER_LIVE_API_KEY", protocol: :compatible, preset: :openrouter, json_mode: :auto,
                                                    base_url: "https://openrouter.ai/api/v1" },
    "openrouter/google/gemma-4-31b-it:free" => { key: "OPENROUTER_LIVE_API_KEY", protocol: :compatible, preset: :openrouter, json_mode: :auto,
                                                   base_url: "https://openrouter.ai/api/v1" }
  }.freeze

  setup do
    @family = families(:dylan_family)
    @category = @family.categories.create!(name: "Coffee Shops")
  end

  test "the free Kilo route needs no named key and uses the anonymous credential" do
    with_env_overrides("AI_LIVE" => "1", "RECORD_CASSETTES" => nil, "KILO_API_KEY" => nil) do
      spec = ROUTES.fetch("kilo/kilo-auto/free")

      assert_nil spec[:key]
      assert ai_cassette_available?("kilo", "generate_categorize_kilo-auto-free", key: spec[:key])
      assert_equal "anonymous", plan_for(:categorize, "kilo", "kilo-auto/free", spec).routes.first.model.endpoint.api_key
    end
  end

  ROUTES.each do |route_name, spec|
    preset, model_name = route_name.split("/", 2)

    test "#{route_name}: categorize answers in the schema" do
      name = "generate_categorize_#{model_name.parameterize}"
      skip_without(preset, name, spec)

      generation = Ai::Generations::CategorizeTransactions.new(
        transactions: [ { id: "txn_1", amount: 4.5, classification: "expense", description: "STARBUCKS 1234 SEATTLE", merchant: nil } ],
        categories: [ { id: @category.id, name: @category.name, is_subcategory: false, parent_id: nil } ], family: @family
      )
      result = with_ai_cassette(preset, name) { generation.call(plan: plan_for(:categorize, preset, model_name, spec)) }

      assert result.success?, result.error&.message
      assert_equal [ "txn_1" ], result.value[:categorizations].map { _1[:transaction_id] }
    end

    test "#{route_name}: bill setup answers in the schema" do
      name = "generate_bill_setup_#{model_name.parameterize}"
      skip_without(preset, name, spec)

      generation = Ai::Generations::SuggestBillSetup.new(
        charges: [ { date: "2026-09-03", amount: "15.49", name: "NETFLIX.COM" }, { date: "2026-10-03", amount: "15.49", name: "NETFLIX.COM" } ],
        categories: [ "Entertainment" ], family: @family
      )
      result = with_ai_cassette(preset, name) { generation.call(plan: plan_for(:bill_setup, preset, model_name, spec)) }

      assert result.success?, result.error&.message
      assert result.value[:name].present?, "two Netflix charges should name the bill"
      assert_includes [ nil, *RecurringTransaction::FrequencyPreset::PRESETS ], result.value[:frequency]
    end
  end

  private
    def skip_without(preset, name, spec)
      return if ai_cassette_available?(preset, name, key: spec[:key])

      credential = spec[:key] ? "#{spec[:key]} set" : "an anonymous credential"
      skip "no cassette ai/#{preset}/#{name}; record with RECORD_CASSETTES=1 and #{credential}"
    end

    def plan_for(feature, preset, model_name, spec)
      api_key = spec[:api_key] || ENV[spec[:key]].presence || "recorded"
      endpoint = Ai::Config::Endpoint.new(name: preset, api_key:,
                                          **spec.slice(:protocol, :preset, :responses_api, :json_mode, :base_url, :location, :extra_headers))
      model = Ai::Config::Model.new(endpoint:, name: model_name, capabilities: %i[structured_output], max_output_tokens: spec.fetch(:max_output_tokens, 1024))
      route = Ai::Route.new(feature:, model:, prompt: Ai::LegacyEnvConfig.prompt_for(feature, endpoint))
      Ai::Plan.new(feature:, lane: Ai::Routes.fetch(feature)[:lane], routes: [ route ])
    end
end
