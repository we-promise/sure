require "test_helper"
require "rubocop"
require Rails.root.join("lib/rubocop/cop/sure/no_ai_env")

# The AI environment variables the app reads, in Ruby and in views, through ENV or the deprecated
# builder's inputs. Sure/NoAiEnv flags a read outside its allowlist; this also covers the
# allowlisted files and ERB, which the cop can't. The list only shrinks: new AI configuration is a
# field (docs/llm-guides/ai-pipeline.md, "Adding a configuration field"), never a variable.
class AiEnvNamesTest < ActiveSupport::TestCase
  KNOWN = %w[
    AI_CONFIG AI_LOCAL_CHAT_FIRST AI_RESPONSE_TIMEOUT
    ANTHROPIC_ACCESS_TOKEN ANTHROPIC_API_KEY ANTHROPIC_BASE_URL ANTHROPIC_MAX_TOKENS ANTHROPIC_MODEL ANTHROPIC_REQUEST_TIMEOUT
    ASSISTANT_MAX_TOOL_CALL_ITERATIONS CATEGORIZATION_PROVIDER
    EMBEDDING_ACCESS_TOKEN EMBEDDING_DIMENSIONS EMBEDDING_MODEL EMBEDDING_URI_BASE
    EXTERNAL_ASSISTANT_AGENT_ID EXTERNAL_ASSISTANT_ALLOWED_EMAILS EXTERNAL_ASSISTANT_MODEL EXTERNAL_ASSISTANT_TOKEN
    EXTERNAL_ASSISTANT_URL
    JEV_API_KEY JEV_CONCURRENCY JEV_ENDPOINT JEV_MODEL JEV_REQUEST_TIMEOUT
    LLM_CONTEXT_WINDOW LLM_JSON_MODE LLM_MAX_ITEMS_PER_CALL LLM_MAX_RESPONSE_TOKENS LLM_PROVIDER
    OPENAI_ACCESS_TOKEN OPENAI_EXTRA_HEADERS OPENAI_MODEL OPENAI_REQUEST_TIMEOUT OPENAI_SUPPORTS_PDF_PROCESSING
    OPENAI_SUPPORTS_RESPONSES_ENDPOINT OPENAI_SUPPORTS_STREAMING OPENAI_URI_BASE
    VECTOR_STORE_PROVIDER
  ].freeze

  # The cop's AI-looking names, as a non-capturing prefix.
  NAME = RuboCop::Cop::Sure::NoAiEnv::AI_NAME.source.delete_prefix("\\A").sub("(", "(?:") + "[A-Z0-9_]*"
  # ENV["X"], ENV.fetch("X"), ENV.key?/has_key?/include?("X"), Setting's integer_from_env("X"), the
  # deprecated builder's inputs (env, raw_env, value, positive) and Ai::LegacyEnvConfig.set?("X"),
  # in single or double quotes.
  READ = /(?:ENV(?:\.fetch|\.key\?|\.has_key\?|\.include\?)?[\[(]\s*|integer_from_env\(|\b(?:env|raw_env|value|positive|set\?)\()["'](#{NAME})["']/

  test "the app reads no AI environment variable beyond the known ones, and each known one is still read" do
    read = Dir[Rails.root.join("{app,config,lib}/**/*.{rb,erb}")].flat_map { File.read(_1).scan(READ).flatten }.to_set

    added = read - KNOWN
    assert_empty added, "New AI environment variables #{added.to_a.join(", ")}: AI configuration is a field in " \
                        "Ai::Config, not a variable. See docs/llm-guides/ai-pipeline.md, \"Adding a configuration field\"."
    gone = KNOWN.to_set - read
    assert_empty gone, "#{gone.to_a.join(", ")} no longer read: remove them from KNOWN"
  end
end
