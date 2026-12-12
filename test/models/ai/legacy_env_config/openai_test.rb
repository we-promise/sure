require "test_helper"

class Ai::LegacyEnvConfig::OpenaiTest < ActiveSupport::TestCase
  test "an OpenAI regional host is hosted OpenAI, so it keeps the Responses API" do
    with_env_overrides("OPENAI_SUPPORTS_RESPONSES_ENDPOINT" => nil) do
      assert_not Ai::LegacyEnvConfig::Openai.custom_endpoint?("https://us.api.openai.com")
      assert Ai::LegacyEnvConfig::Openai.supports_responses_endpoint?("https://us.api.openai.com")
      assert_not Ai::LegacyEnvConfig::Openai.supports_responses_endpoint?("https://custom.example/v1")
    end
  end

  test "only OpenAI's own hosts count as a hosted OpenAI endpoint" do
    [ "https://api.openai.com", "https://api.openai.com/v1/", "https://us.api.openai.com", "https://EU.api.openai.com/v1" ].each do |url|
      assert Ai::LegacyEnvConfig::Openai.hosted_endpoint?(url), url
    end

    [ "http://us.api.openai.com", "https://evil-api.openai.com", "https://api.openai.com.example.com",
      "https://us.api.openai.com/proxy", "https://us.api.openai.com:8443", "https://custom.example/v1", "not a url" ].each do |url|
      assert_not Ai::LegacyEnvConfig::Openai.hosted_endpoint?(url), url
    end
  end

  test "effective_model uses Setting when ENV is unset" do
    Setting.stubs(:openai_model).returns("llama3")
    with_env_overrides("OPENAI_MODEL" => nil) do
      assert_equal "llama3", Ai::LegacyEnvConfig::Openai.effective_model
    end
  end

  test "effective_model treats blank ENV as unset and uses Setting" do
    Setting.stubs(:openai_model).returns("llama3")
    with_env_overrides("OPENAI_MODEL" => "") do
      assert_equal "llama3", Ai::LegacyEnvConfig::Openai.effective_model
    end
  end

  test "effective_model prefers ENV over Setting" do
    Setting.stubs(:openai_model).returns("llama3")
    with_env_overrides("OPENAI_MODEL" => "gpt-4o") do
      assert_equal "gpt-4o", Ai::LegacyEnvConfig::Openai.effective_model
    end
  end

  test "effective_model falls back to default when ENV and Setting are blank" do
    with_env_overrides("OPENAI_MODEL" => "") do
      Setting.stubs(:openai_model).returns(nil)
      assert_equal Ai::LegacyEnvConfig::Openai::DEFAULT_MODEL, Ai::LegacyEnvConfig::Openai.effective_model

      Setting.stubs(:openai_model).returns("")
      assert_equal Ai::LegacyEnvConfig::Openai::DEFAULT_MODEL, Ai::LegacyEnvConfig::Openai.effective_model
    end
  end

  test "request_timeout uses ENV then Setting then default" do
    Setting.stubs(:openai_request_timeout).returns(nil)
    with_env_overrides("OPENAI_REQUEST_TIMEOUT" => nil) do
      assert_equal Ai::LegacyEnvConfig::Openai::DEFAULT_REQUEST_TIMEOUT, Ai::LegacyEnvConfig::Openai.request_timeout
    end

    Setting.stubs(:openai_request_timeout).returns(180)
    with_env_overrides("OPENAI_REQUEST_TIMEOUT" => nil) do
      assert_equal 180, Ai::LegacyEnvConfig::Openai.request_timeout
    end

    Setting.stubs(:openai_request_timeout).returns(180)
    with_env_overrides("OPENAI_REQUEST_TIMEOUT" => "300") do
      assert_equal 300, Ai::LegacyEnvConfig::Openai.request_timeout
    end
  end

  test "extra_headers parses valid JSON, stringifies keys and values, drops blanks" do
    with_env_overrides("OPENAI_EXTRA_HEADERS" => '{"x-session": "abc", "Retry": 3, "empty": "", "drop": null}') do
      assert_equal({ "x-session" => "abc", "Retry" => "3" }, Ai::LegacyEnvConfig::Openai.extra_headers)
    end
  end

  test "extra_headers stringifies nested values Ruby-style" do
    with_env_overrides("OPENAI_EXTRA_HEADERS" => '{"x-meta":{"a":1}}') do
      assert_equal({ "x-meta" => '{"a" => 1}' }, Ai::LegacyEnvConfig::Openai.extra_headers)
    end
  end

  test "extra_headers returns empty hash for unset, blank, malformed, and non-object JSON" do
    with_env_overrides("OPENAI_EXTRA_HEADERS" => nil) do
      assert_equal({}, Ai::LegacyEnvConfig::Openai.extra_headers)
    end

    with_env_overrides("OPENAI_EXTRA_HEADERS" => "  ") do
      assert_equal({}, Ai::LegacyEnvConfig::Openai.extra_headers)
    end

    with_env_overrides("OPENAI_EXTRA_HEADERS" => "{not json") do
      Rails.logger.expects(:error).with(regexp_matches(/OPENAI_EXTRA_HEADERS is not valid JSON/))
      assert_equal({}, Ai::LegacyEnvConfig::Openai.extra_headers)
    end

    with_env_overrides("OPENAI_EXTRA_HEADERS" => "[1,2]") do
      Rails.logger.expects(:error).with(regexp_matches(/must be a JSON object/))
      assert_equal({}, Ai::LegacyEnvConfig::Openai.extra_headers)
    end
  end

  test "extra headers knob is documented in hosting docs and env examples" do
    doc = Rails.root.join("docs/hosting/ai.md").read
    assert_includes doc, "OPENAI_EXTRA_HEADERS"
    assert_includes doc, "{session_id}"

    assert_includes Rails.root.join(".env.example").read, "OPENAI_EXTRA_HEADERS"
    assert_includes Rails.root.join(".env.local.example").read, "OPENAI_EXTRA_HEADERS"
  end
end
