require "test_helper"

class Assistant::ExternalConfigTest < ActiveSupport::TestCase
  test "config reads URL from environment with priority over Setting" do
    with_env_overrides("EXTERNAL_ASSISTANT_URL" => "http://from-env/v1/chat") do
      assert_equal "http://from-env/v1/chat", Assistant::External.config.url
      assert_equal "openclaw/main", Assistant::External.config.model
      assert_equal "main", Assistant::External.config.agent_id
    end
  end

  test "config falls back to Setting when env var is absent" do
    Setting.external_assistant_url = "http://from-setting/v1/chat"
    Setting.external_assistant_token = "setting-token"

    with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil) do
      assert_equal "http://from-setting/v1/chat", Assistant::External.config.url
      assert_equal "setting-token", Assistant::External.config.token
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
  end

  test "config reads external model and derives the routing agent id" do
    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://example.com/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/finance-bot"
    ) do
      assert_equal "openclaw/finance-bot", Assistant::External.config.model
      assert_equal "finance-bot", Assistant::External.config.agent_id
      assert_equal "test-token", Assistant::External.config.token
    end
  end

  test "configured? returns true only when URL and token are both present" do
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil

    with_env_overrides("EXTERNAL_ASSISTANT_URL" => "http://x", "EXTERNAL_ASSISTANT_TOKEN" => nil) do
      assert_not Assistant::External.configured?
    end

    # URL + token installs keep the pre-discovery implicit "main" agent.
    with_env_overrides("EXTERNAL_ASSISTANT_URL" => "http://x", "EXTERNAL_ASSISTANT_TOKEN" => "t", "EXTERNAL_ASSISTANT_MODEL" => nil, "EXTERNAL_ASSISTANT_AGENT_ID" => nil) do
      assert Assistant::External.configured?
      assert_equal "openclaw/main", Assistant::External.config.model
    end

    with_env_overrides("EXTERNAL_ASSISTANT_URL" => "http://x", "EXTERNAL_ASSISTANT_TOKEN" => "t", "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main") do
      assert Assistant::External.configured?
    end
  end

  test "legacy agent id maps to a model only while no model is selected" do
    with_env_overrides("EXTERNAL_ASSISTANT_MODEL" => nil, "EXTERNAL_ASSISTANT_AGENT_ID" => "finance-bot") do
      assert_equal "openclaw/finance-bot", Assistant::External.config.model
      assert_equal "finance-bot", Assistant::External.config.agent_id
    end

    with_env_overrides("EXTERNAL_ASSISTANT_MODEL" => "openclaw/research", "EXTERNAL_ASSISTANT_AGENT_ID" => "finance-bot") do
      assert_equal "openclaw/research", Assistant::External.config.model
      assert_equal "research", Assistant::External.config.agent_id
    end
  end

  test "selected model wins over a stale stored legacy agent id" do
    Setting.external_assistant_agent_id = "old-bot"
    Setting.external_assistant_model = "openclaw/new-bot"

    with_env_overrides("EXTERNAL_ASSISTANT_MODEL" => nil, "EXTERNAL_ASSISTANT_AGENT_ID" => nil) do
      assert_equal "openclaw/new-bot", Assistant::External.config.model
      assert_equal "new-bot", Assistant::External.config.agent_id
    end
  ensure
    Setting.external_assistant_agent_id = nil
    Setting.external_assistant_model = nil
  end
end
