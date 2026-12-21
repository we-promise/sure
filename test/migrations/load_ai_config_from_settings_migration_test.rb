# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261208000002_load_ai_config_from_settings")

# The migration calls app code (Ai::LegacyEnvConfig, Ai::ConfigLoader, AiEndpoint), and an install
# that skips releases runs it with a later release's code. Running it here against the current
# code keeps a change to those classes from breaking it unseen.
class LoadAiConfigFromSettingsMigrationTest < ActiveSupport::TestCase
  include AiTestHelper

  setup do
    AiEndpoint.destroy_all
    Setting.where(var: Ai::LegacyEnvConfig::SETTING_FIELDS.map(&:to_s)).delete_all
    Setting.clear_cache
  end

  def migrate = ActiveRecord::Migration.suppress_messages { LoadAiConfigFromSettings.new.up }

  test "settings saved in the UI become the tables, and this container's ENV is never read" do
    Setting.openai_access_token = "sk-stored"
    Setting.openai_uri_base = "https://gateway.example.test/v1"
    Setting.openai_model = "gpt-4.1-mini"

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge(
      "OPENAI_ACCESS_TOKEN" => "sk-env", "OPENAI_MODEL" => "gpt-env", "ANTHROPIC_API_KEY" => "sk-ant-env"
    )) { migrate }

    config = Ai::Config.from_tables
    assert_equal [ "openai_compatible", "sk-stored", "https://gateway.example.test/v1" ],
                 config.endpoints.sole.then { [ _1.name, _1.api_key, _1.base_url ] }
    assert_equal "gpt-4.1-mini", config.routes_for(:categorize).first.model.name
    assert_equal "ui", Setting.ai_config_source
  end

  test "a token saved in plaintext, as releases before v0.7.0 did, is moved" do
    Setting.create!(var: "openai_access_token", value: "sk-plaintext")
    Setting.clear_cache

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }) { migrate }

    assert_equal "sk-plaintext", Ai::Config.from_tables.endpoints.sole.api_key
  end

  test "a saved URL the tables refuse leaves them empty rather than stopping the upgrade" do
    Setting.openai_access_token = "sk-stored"
    Setting.openai_uri_base = "gateway.example.test/v1"

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }) { migrate }

    assert_not AiEndpoint.exists?
  end

  test "a saved timeout too big for its column leaves the tables empty rather than stopping the upgrade" do
    Setting.openai_access_token = "sk-stored"
    Setting.openai_request_timeout = 3_000_000_000

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }) { migrate }

    assert_not AiEndpoint.exists?
  end

  test "once Ai::LegacyEnvConfig is deleted, it skips and says so" do
    Setting.openai_access_token = "sk-stored"
    migration = LoadAiConfigFromSettings.new
    migration.stubs(:legacy).returns(nil)
    migration.expects(:say).with(regexp_matches(/AI settings saved in the UI before it are not moved/))

    migration.up
    assert_not AiEndpoint.exists?
  end

  test "nothing saved, or tables already filled, leaves the tables alone" do
    migrate
    assert_not AiEndpoint.exists?

    Setting.openai_access_token = "sk-stored"
    AiEndpoint.create!(name: "kept", protocol: "compatible", location: "local", base_url: "http://llm:8080/v1")
    migrate
    assert_equal %w[kept], AiEndpoint.pluck(:name)
  end
end
