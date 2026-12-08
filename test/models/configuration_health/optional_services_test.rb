require "test_helper"

class ConfigurationHealth::OptionalServicesTest < ActiveSupport::TestCase
  ENVIRONMENT = LangfuseTracing::REQUIRED_ENV.index_with(nil).freeze

  setup do
    @health = ConfigurationHealth::OptionalServices.new
  end

  test "Langfuse is not configured when no environment key is set" do
    with_environment do
      assert_equal :not_configured, @health.langfuse.status
    end
  end

  test "Langfuse reports the missing keys when only some are set" do
    with_environment("LANGFUSE_PUBLIC_KEY" => "private-value", "LANGFUSE_SECRET_KEY" => "private-value") do
      check = @health.langfuse
      assert_equal :incomplete, check.status
      assert_equal %w[LANGFUSE_HOST], check.settings
      assert_equal :warning, check.tone
      assert_no_match(/private-value/, check.inspect)
    end
  end

  test "Langfuse is configured with keys and host without initializing a client" do
    LangfuseTracing.expects(:new).never
    with_environment(
      "LANGFUSE_PUBLIC_KEY" => "private-public",
      "LANGFUSE_SECRET_KEY" => "private-secret",
      "LANGFUSE_HOST" => "https://langfuse.home.test"
    ) do
      assert_equal :configured, @health.langfuse.status
      assert_no_match(/private-/, @health.langfuse.inspect)
    end
  end

  private
    def with_environment(overrides = {}, &block)
      ClimateControl.modify(ENVIRONMENT.merge(overrides), &block)
    end
end
