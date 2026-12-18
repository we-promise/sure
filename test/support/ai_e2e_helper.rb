# End-to-end AI tests (test/e2e/ai/): the app configured the way a self-hoster configures it (an
# AI config file, test/support/ai_configs/e2e/<setup>.yml, loaded as AI_CONFIG), against free live
# models, through the real entry points. One test still configures Kilo through the deprecated AI
# ENV, until those variables are removed. Run with AI_E2E=1; `ai-e2e.yml` runs them on every v*
# tag. Without it they skip, so `bin/rails test` stays offline.
#
# Assertions check shape (records changed, usage written, no error logged), never accuracy:
# that's the evals' job.
#
# The live models: Kilo's `kilo-auto/free` for generation, OpenCode Zen's `jev-1.13-free` for
# judging, OpenRouter's free decisions stand-in `parallel/decisions-fast:free` (see
# test/models/ai/live/openrouter_jev_live_test.rb), and Cohere's `embed-v5.0-fast` for documents.
module AiE2eHelper
  KILO_URL = "https://api.kilo.ai/api/gateway".freeze
  def kilo_url = ENV["KILO_BASE_URL"].presence || KILO_URL
  KILO_MODEL = "kilo-auto/free".freeze
  # The setups with_live_ai loads, one AI config file each.
  CONFIGS = Rails.root.join("test/support/ai_configs/e2e")
  # Cohere's OpenAI-compatible embeddings, on a free trial key: the one leg that needs a key.
  COHERE_KEY = "COHERE_LIVE_API_KEY".freeze

  def self.included(base)
    base.setup do
      skip "set AI_E2E=1 to run against live models" unless ENV["AI_E2E"] == "1"

      Ai::Config.override = nil
      Ai::LegacyEnvConfig.unreachably_warned = nil
    end
  end

  # Loads CONFIGS/<setup>.yml as AI_CONFIG, the way an AI worker does at boot, and runs the block
  # with the network on:
  # - :kilo, Kilo's gateway answers every feature;
  # - :jev, Jev categorizes, with Kilo as its shadow;
  # - :jev_shadow, Kilo categorizes and every run also runs on Jev;
  # - :cohere, :kilo plus documents embedded by Cohere into pgvector (skips without its key).
  # Kilo's free model answers anonymously; KILO_API_KEY and KILO_ORG_ID, when set, raise its rate
  # limits. The e2e job sets AI_E2E, not AI_LIVE, so enable the network guard in the same scoped
  # overrides; ClimateControl puts the caller's environment back afterwards.
  def with_live_ai(setup = :kilo, &block)
    skip "set #{COHERE_KEY} to run the embeddings leg" if setup == :cohere && ENV[COHERE_KEY].blank?

    env = { AI_LIVE: "1", AI_CONFIG: config_file(setup).to_s, KILO_BASE_URL: kilo_url,
            KILO_API_KEY: ENV["KILO_API_KEY"].presence || "anonymous", JEV_LIVE_API_KEY: ENV["JEV_LIVE_API_KEY"].presence || "public" }
    with_env_overrides(env) do
      Ai::ConfigFile.boot!
      with_ai_live(&block)
    end
  end

  # Kilo for every feature, configured through the deprecated AI ENV, which upgraded installs
  # still use.
  def with_legacy_live_ai(&block)
    # Jev also reads the Setting whose default came from the host's boot-time JEV_API_KEY; this
    # run must not configure that client.
    Setting.stubs(:jev_api_key).returns(nil)
    with_env_overrides({ AI_LIVE: "1", AI_CONFIG: nil }.merge(kilo_env)) do
      load_legacy_ai_config!
      with_ai_live(&block)
    end
  end

  def assert_ai_usage(family, feature)
    rows = family.llm_usages.where(operation: feature.to_s)
    assert rows.exists?, "no llm_usages row for #{feature}"
    assert_equal [ "succeeded" ], rows.distinct.pluck(:status), "a #{feature} call failed: #{rows.where.not(status: "succeeded").pluck(:metadata)}"
  end

  def assert_no_ai_errors
    errors = DebugLogEntry.where(level: "error").pluck(:source, :message, :metadata)
    assert_empty errors, "errors logged during the run"
  end

  private
    # KILO_ORG_ID is optional and a config file can't leave a header out, so with it set the
    # setup is copied with the header added.
    def config_file(setup)
      file = CONFIGS.join("#{setup}.yml")
      return file if ENV["KILO_ORG_ID"].blank?

      key_line = %(  api_key: "${KILO_API_KEY}"\n)
      Rails.root.join("tmp", "ai_e2e_#{setup}.yml").tap do |copy|
        copy.write(file.read.sub(key_line, key_line + %(  extra_headers:\n    X-KiloCode-OrganizationId: "${KILO_ORG_ID}"\n)))
      end
    end

    def kilo_env
      {
        OPENAI_ACCESS_TOKEN: ENV["KILO_API_KEY"].presence || "anonymous",
        OPENAI_URI_BASE: kilo_url,
        OPENAI_MODEL: KILO_MODEL,
        OPENAI_EXTRA_HEADERS: ({ "X-KiloCode-OrganizationId" => ENV["KILO_ORG_ID"] }.to_json if ENV["KILO_ORG_ID"].present?),
        # Ai::LegacyEnvConfig's 2,048-token guard for custom servers is for small local models; a
        # self-hoster on a gateway sets a real window, and chat's tool list doesn't fit the guard.
        LLM_CONTEXT_WINDOW: "32000",
        # A free reasoning model reading a whole statement takes longer than the 60-second default.
        OPENAI_REQUEST_TIMEOUT: "300",
        LLM_PROVIDER: "openai",
        ANTHROPIC_API_KEY: nil, ANTHROPIC_ACCESS_TOKEN: nil, VECTOR_STORE_PROVIDER: nil,
        CATEGORIZATION_PROVIDER: "llm", JEV_API_KEY: nil
      }
    end
end
