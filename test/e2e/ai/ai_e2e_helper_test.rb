require "test_helper"
require_relative "chat_system_test"

# The env scoping shared by every e2e test, checked without making a live request.
class AiE2eHelperTest < ActiveSupport::TestCase
  include AiE2eHelper

  # AiE2eHelper skips its own tests unless AI_E2E=1; this one checks the helper offline.
  def before_setup
    @previous_ai_e2e = ENV["AI_E2E"]
    ENV["AI_E2E"] = "1"
    super
  end

  def after_teardown
    super
  ensure
    ENV["AI_E2E"] = @previous_ai_e2e
  end

  test "with_live_ai enables the network for its scope without AI_LIVE in the environment" do
    with_env_overrides("AI_LIVE" => nil, "RECORD_CASSETTES" => nil) do
      assert_equal "1", with_live_ai { ENV["AI_LIVE"] }
      assert_equal "1", with_live_ai(:jev) { ENV["AI_LIVE"] }
      assert_nil ENV["AI_LIVE"], "the caller's AI_LIVE was restored"
    end
  end

  test "the deprecated-ENV run ignores the host's stored Jev key" do
    with_env_overrides("JEV_API_KEY" => nil) do
      Setting.stubs(:jev_api_key).returns("host-key")

      with_legacy_live_ai { assert_not Ai::LegacyEnvConfig::Jev.configured? }
    end
  end

  test "each setup's config file loads, routed as its name says" do
    with_env_overrides("KILO_BASE_URL" => "https://gateway.example.test/v1", "KILO_ORG_ID" => nil, COHERE_KEY => "test") do
      with_live_ai { assert_equal "https://gateway.example.test/v1", route(:chat).endpoint.base_url }
      with_live_ai(:jev) do
        assert_equal :jev, route(:categorize).endpoint.protocol
        assert_equal "kilo", route(:shadow_categorize).endpoint.name
      end
      with_live_ai(:jev_shadow) do
        assert_equal "kilo", route(:categorize).endpoint.name
        assert_equal :jev, route(:shadow_categorize).endpoint.protocol
        assert_equal 1.0, Ai::Config.current.shadow_rates.with_indifferent_access[:categorize]
      end
      with_live_ai(:cohere) { assert_equal "cohere", route(:embed).endpoint.name }
      with_legacy_live_ai { assert_equal "https://gateway.example.test/v1", route(:chat).endpoint.base_url }
    end
  end

  test "KILO_ORG_ID adds Kilo's organization header" do
    with_env_overrides("KILO_ORG_ID" => "org-1") do
      with_live_ai { assert_equal({ "X-KiloCode-OrganizationId" => "org-1" }, route(:chat).endpoint.extra_headers) }
    end
  end

  test "the chat system test leaves the browser alone when AI_E2E is unset" do
    with_env_overrides("AI_E2E" => nil) do
      system_test = AiE2eChatSystemTest.new("chat round-trip")
      system_test.define_singleton_method(:page) { flunk "Selenium was started for an offline e2e run" }

      assert_nil system_test.send(:reset_viewport)
    end
  end

  private
    def route(feature) = Ai::Config.current.routes_for(feature).first
end
