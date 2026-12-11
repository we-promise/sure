require "test_helper"

class Ai::Instrumentation::RedactorTest < ActiveSupport::TestCase
  test "a URL loses its credentials, query and fragment" do
    assert_equal "https://llm.example.test/v1", Ai::Instrumentation::Redactor.url("https://user:pass@llm.example.test/v1?key=abc#top")
  end

  test "a URL that doesn't parse is masked whole, since its credentials can't be found reliably" do
    assert_equal "[REDACTED]", Ai::Instrumentation::Redactor.url("http://user:pa/ss@llm example/v1?key=abc")
  end

  test "a blank URL stays nil" do
    assert_nil Ai::Instrumentation::Redactor.url("")
  end

  test "the redactor masks key shapes, authorization values and the endpoint's own key" do
    text = "key sk-proj-abcdefghijkl Bearer abc.def.ghi123 api_key=hunter22hunter custom-secret-value"

    scrubbed = Ai::Instrumentation::Redactor.scrub(text, secrets: [ "custom-secret-value" ])

    %w[sk-proj-abcdefghijkl abc.def.ghi123 hunter22hunter custom-secret-value].each { assert_not_includes scrubbed, _1 }
    assert_includes scrubbed, "Bearer [REDACTED]"
    assert_includes scrubbed, "api_key=[REDACTED]"
  end
end
