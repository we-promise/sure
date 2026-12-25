require "test_helper"

# The deprecated ENV path, loaded into the ai_* tables as an AI worker loads it, resolves every
# supported setup to the routes the code not yet on the router would use, so moving a feature
# onto the router changes nothing unless it means to. Every process reads those rows.
class AiConfigTest < ActiveSupport::TestCase
  include AiLegacySetups

  LLM_FEATURES = Ai::LegacyEnvConfig::LLM_FEATURES
  # The preferred LLM provider that has a key (LLM_PROVIDER, else OpenAI first) and its model, which
  # the deprecated ENV path must keep giving.
  PreferredLlm = Data.define(:endpoints, :model)
  BrokenProvider = Class.new(StandardError)

  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)   # AI switch on
  end

  # Setups where PDF import refuses to run: its model has no PDF support (extract_pdf's route
  # lists only a model with `vision`).
  PDF_IMPORT_OFF = %w[C8].freeze

  SETUPS.each_key do |id|
    test "#{id}: every non-chat feature's first route is the preferred provider and its model" do
      in_ai_setup(id, family: @family) do
        preferred = preferred_llm
        LLM_FEATURES.each do |feature|
          expected = feature == :extract_pdf && PDF_IMPORT_OFF.include?(id) ? nil : preferred
          assert_same_route(expected, Ai.plan(feature, family: @family, user: @user), "#{id} #{feature}")
        end

        assert_same_route(jev_chosen? ? :jev : preferred, Ai.plan(:categorize, family: @family), "#{id} categorize")
        assert_operator Ai::Config.current.routes_for(:categorize).size, :<=, 1, "#{id} categorize lists one model"
        LLM_FEATURES.each { |feature| assert_operator Ai::Config.current.routes_for(feature).size, :<=, 1, "#{id} #{feature} lists one model" }
      end
    end
  end

  # The instance's choice: Jev for every family when it's chosen and reachable,
  # the preferred LLM otherwise, and the shadow route runs the other one.

  test "C7's LLM_PROVIDER=anthropic picks Anthropic, so its routes are compared against Anthropic's" do
    in_ai_setup("C7", family: @family) do
      assert_equal %w[anthropic], preferred_llm.endpoints
      assert_equal "anthropic", Ai.plan(:extract_pdf, family: @family, user: @user).route.endpoint.name
    end
  end

  test "a setup's settings take effect after an earlier setup in the same test, as ai_agreement_test runs them" do
    in_ai_setup("C1", family: @family) { }

    in_ai_setup("M3", family: @family) do
      assert_equal "sk-setting", Setting.openai_access_token
      assert_equal "gpt-4.1-mini", Ai::Config.current.routes_for(:categorize).first.model.name
    end
  end
  test "the instance's Jev choice categorizes every family on Jev, shadowed by the preferred LLM" do
    in_ai_setup("M1", family: @family) do
      [ @family, families(:empty) ].each do |family|
        assert_equal "jev", Ai.plan(:categorize, family:).route.endpoint.name
        assert_same_route(preferred_llm, Ai.plan(:shadow_categorize, family:), "M1 shadow_categorize")
      end
    end

    in_ai_setup("C2", family: @family) do
      assert_nil Ai.plan(:shadow_categorize, family: @family), "no Jev key: nothing to compare with"
    end
  end

  # The registry can't build the preferred provider (Anthropic on a custom URL with no model),
  # so nothing runs. The router plans nothing either, rather than falling through to
  # OpenAI.
  test "a preferred provider that can't be built: the router plans nothing" do
    broken = OPENAI.merge(ANTHROPIC).merge("LLM_PROVIDER" => "anthropic", "ANTHROPIC_BASE_URL" => "https://gateway.example.test")

    with_env_overrides(CONTROLLED.index_with { nil }.merge(broken)) do
      assert_raises(BrokenProvider) { preferred_llm }   # stops at the broken preferred provider
      load_legacy_ai_config!
      (LLM_FEATURES + %i[categorize]).each { |feature| assert_nil Ai.plan(feature, family: @family, user: @user), feature }
    end
  end

  test "Settings-only installs get the same embedding server as their LLM" do
    VectorStore::Pgvector.stubs(:available?).returns(true)

    in_ai_setup("M3", family: @family) do
      with_env_overrides("VECTOR_STORE_PROVIDER" => "pgvector") do
        load_legacy_ai_config!
        assert_equal "https://gateway.example.test/v1", VectorStore.embedding_config.endpoint.base_url
        assert_equal "sk-setting", VectorStore.embedding_config.endpoint.api_key
      end
    end
  end

  test "the web and a worker read the same snapshot from the same rows, whatever their own ENV" do
    in_ai_setup("M2", family: @family) do
      worker = Ai::Config::Structure.from_config(Ai::Config.current)

      # The web container has none of the AI variables, or other ones: it never loads them.
      with_env_overrides(CONTROLLED.index_with { nil }.merge("OPENAI_ACCESS_TOKEN" => "sk-web", "AI_CONFIG" => "/nowhere.yml")) do
        Ai::Config.instance_variable_set(:@snapshot, nil)
        assert_equal worker, Ai::Config::Structure.from_config(Ai::Config.current)
      end
    end
  end

  test "a reload elsewhere reaches this process at its next request or job" do
    Ai::Config.current
    AiModel.where(name: "qwen3-8b").update_all(context_window: 1234)
    Ai::Config.expire

    assert_equal 1234, Ai::Config.current.models.find { _1.name == "qwen3-8b" }.context_window
  end

  private
    # The instance chose Jev and it has a key, at the default (reachable) endpoint.
    def jev_chosen?
      Ai::LegacyEnvConfig.categorization_provider == "jev" && Ai::LegacyEnvConfig::Jev.configured?
    end

    def assert_same_route(provider, plan, message)
      if provider.nil?
        assert_nil plan, "#{message}: nothing should run, the router planned #{plan&.route.inspect}"
        return
      end

      assert plan, "#{message}: expected #{provider.inspect}, the router has no route"
      if provider == :jev
        assert_equal [ "jev", Ai::LegacyEnvConfig::Jev.effective_model ], [ plan.route.endpoint.name, plan.model.name ], message
        return
      end

      assert_includes provider.endpoints, plan.route.endpoint.name, message
      assert_equal provider.model, plan.model.name, message
    end

    def preferred_llm
      order = Setting.llm_provider == "anthropic" ? %i[anthropic openai] : %i[openai anthropic]
      order.each do |name|
        llm = name == :openai ? openai_llm : anthropic_llm
        return llm if llm
      end
      nil
    end

    # A custom server with no model built nothing, and the next provider was tried.
    def openai_llm
      return unless (ENV["OPENAI_ACCESS_TOKEN"].presence || Setting.openai_access_token).present?

      uri_base = ENV["OPENAI_URI_BASE"].presence || Setting.openai_uri_base
      model = ENV["OPENAI_MODEL"].presence || Setting.openai_model
      return if Ai::LegacyEnvConfig::Openai.custom_endpoint?(uri_base) && model.blank?

      PreferredLlm.new(endpoints: %w[openai openai_compatible], model: model.presence || Ai::LegacyEnvConfig::Openai::DEFAULT_MODEL)
    end

    # A custom URL with no model raised, which stopped the search.
    def anthropic_llm
      return unless (ENV["ANTHROPIC_ACCESS_TOKEN"].presence || ENV["ANTHROPIC_API_KEY"].presence || Setting.anthropic_access_token).present?

      base_url = ENV["ANTHROPIC_BASE_URL"].presence || Setting.anthropic_base_url
      model = ENV["ANTHROPIC_MODEL"].presence || Setting.anthropic_model
      raise BrokenProvider, "a custom Anthropic URL needs a model" if base_url.present? && model.blank?

      PreferredLlm.new(endpoints: %w[anthropic], model: model.presence || Ai::LegacyEnvConfig::Anthropic::DEFAULT_MODEL)
    end
end
