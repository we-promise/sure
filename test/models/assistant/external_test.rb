require "test_helper"

class Assistant::ExternalTest < ActiveSupport::TestCase
  CONFIGURED = {
    "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
    "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
    "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
  }.freeze

  setup do
    @chat = chats(:two)
    @chat.user.family.update!(assistant_type: "external")
    @chat.messages.create!(role: "user", content: "What is my net worth?")
  end

  test "streams the agent's answer into an assistant message with the agent's model" do
    mock_external_sse_response(sse("Your net worth", " is $124,200.", model: "ext-agent:main"))

    with_env_overrides(CONFIGURED) do
      assert_difference -> { @chat.messages.where(role: "assistant").count } do
        Assistant::External.new(@chat).respond
      end
    end

    reply = @chat.messages.where(role: "assistant").last
    assert_equal "Your net worth is $124,200.", reply.content
    assert_equal "ext-agent:main", reply.ai_model
    assert_nil @chat.reload.reply_error
  end

  test "sends the chat's messages and the family as the user" do
    capture = mock_external_sse_response(sse("OK"))

    with_env_overrides(CONFIGURED) { Assistant::External.new(@chat).respond }

    body = JSON.parse(capture[0].body)
    assert_equal "sure-family-#{@chat.user.family_id}", body["user"]
    assert_equal [ "user", "What is my net worth?" ], body["messages"].last.values_at("role", "content")
  end

  test "an unconfigured agent leaves a reply error and no message" do
    with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil, "EXTERNAL_ASSISTANT_MODEL" => nil) do
      Setting.stubs(:external_assistant_url).returns(nil)
      Setting.stubs(:external_assistant_token).returns(nil)

      assert_no_difference -> { @chat.messages.count } do
        Assistant::External.new(@chat).respond
      end
    end

    assert_equal I18n.t("chat.errors.unavailable"), @chat.reload.reply_error
  end

  test "a connection failure leaves a reply error and no message" do
    Net::HTTP.any_instance.stubs(:request).raises(Errno::ECONNREFUSED, "Connection refused")
    Assistant::External::Client.any_instance.stubs(:sleep)

    with_env_overrides(CONFIGURED) do
      assert_no_difference -> { @chat.messages.count } do
        Assistant::External.new(@chat).respond
      end
    end

    assert @chat.reload.reply_error.present?
  end

  test "an empty answer leaves a reply error and no message" do
    mock_external_sse_response(%(data: {"choices":[{"delta":{}}],"model":"m"}\n\ndata: [DONE]\n\n))

    with_env_overrides(CONFIGURED) do
      assert_no_difference -> { @chat.messages.count } do
        Assistant::External.new(@chat).respond
      end
    end

    assert_equal I18n.t("chat.errors.no_answer", reason: "empty"), @chat.reload.reply_error
  end

  test "until the agent writes, the person's message is the chat's last, so a lost worker's chat is answered" do
    Net::HTTP.any_instance.stubs(:request).raises(SignalException, "TERM")

    with_env_overrides(CONFIGURED) do
      assert_raises(SignalException) { Assistant::External.new(@chat).respond }
    end

    assert @chat.reload.awaiting_reply?
  end

  test "a reply broken off by a failure stays to read, and Retry writes it again" do
    Assistant::External::Client.any_instance.stubs(:chat).yields("Your net worth").raises(Errno::ECONNRESET)

    with_env_overrides(CONFIGURED) { Assistant::External.new(@chat).respond }
    broken = @chat.messages.where(role: "assistant").sole

    assert_equal [ "Your net worth", "error" ], [ broken.content, broken.finish_reason.to_s ]
    assert @chat.reload.retry!
    assert_not Message.exists?(broken.id)
  end

  private
    def sse(*texts, model: "m")
      texts.map { %(data: {"choices":[{"delta":{"content":#{_1.to_json}}}],"model":"#{model}"}\n\n) }.join + "data: [DONE]\n\n"
    end

    def mock_external_sse_response(sse_body)
      capture = []
      mock_response = stub("response")
      mock_response.stubs(:code).returns("200")
      mock_response.stubs(:is_a?).with(Net::HTTPSuccess).returns(true)
      mock_response.stubs(:read_body).yields(sse_body)

      mock_http = stub("http")
      mock_http.stubs(:use_ssl=)
      mock_http.stubs(:open_timeout=)
      mock_http.stubs(:read_timeout=)
      mock_http.stubs(:request).with do |req|
        capture[0] = req
        true
      end.yields(mock_response)

      Net::HTTP.stubs(:new).returns(mock_http)
      capture
    end
end
