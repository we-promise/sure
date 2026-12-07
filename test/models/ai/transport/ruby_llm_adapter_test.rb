require "test_helper"

class Ai::Transport::RubyLlmAdapterTest < ActiveSupport::TestCase
  setup do
    @transport = Ai::Transport.for(ai_endpoint(api_key: "sk-test-secret-123456"))
  end

  test "an option RubyLLM refuses becomes Refused" do
    error = assert_raises(Ai::Error::Refused) do
      @transport.send(:mapping_errors) { RubyLLM::Attachment.new("statement.pdf", resolution: :huge) }
    end

    assert_match "resolution must be one of", error.message
  end

  test "an attachment the provider can't take is Refused, not an unusable answer" do
    error = assert_raises(Ai::Error::Refused) do
      @transport.send(:mapping_errors) { raise RubyLLM::UnsupportedAttachmentError, "audio/mpeg" }
    end

    assert_match "Unsupported attachment type: audio/mpeg", error.message
  end

  test "an ArgumentError from Sure's own code stays a bug" do
    assert_raises(ArgumentError) { @transport.send(:mapping_errors) { Integer("not a number") } }
  end

  test "a wrong call into RubyLLM stays a bug" do
    assert_raises(ArgumentError) { @transport.send(:mapping_errors) { RubyLLM::Attachment.new } }
  end

  test "the RubyLLM context for chat completions splits think tags, so answers are what's parsed" do
    context = @transport.send(:ruby_llm_context)

    assert_equal true, context.config.split_think_tags
  end

  test "a persisted chat's run counts as crashed only after a request could have waited its whole timeout" do
    assert_operator Ai::Transport.for(ai_endpoint(name: "agent", timeout_seconds: 900)).send(:ruby_llm_context).config.max_run_time, :>, 900
    assert_equal 600, @transport.send(:ruby_llm_context, timeout: 30).config.max_run_time
  end

  # RubyLLM strips one provider's reasoning before another sees it, so each endpoint is a provider
  # of its own, and each reads its own protocol setting.
  test "each endpoint chats as a RubyLLM provider of its own, on its own protocol" do
    local = Ai::Transport.for(ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1"))
    cloud = Ai::Transport.for(ai_endpoint(name: "openai", preset: :openai, responses_api: true))

    slugs = [ local, cloud ].map { _1.send(:chat_provider) }

    assert_equal %i[sure_gpu sure_openai], slugs
    assert_equal %w[sure_gpu sure_openai], slugs.map { RubyLLM::Provider.providers.fetch(_1).slug }
    assert_equal :chat_completions, local.send(:ruby_llm_context).config.sure_gpu_protocol
    assert_equal :responses, cloud.send(:ruby_llm_context).config.sure_openai_protocol
  end
end
