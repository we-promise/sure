require "test_helper"

class AssistantTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper, ProviderTestHelper

  test "default registry includes the analytical read tools and gates preview reads" do
    default_classes = Assistant.function_classes

    assert_includes default_classes, Assistant::Function::GetMerchants
    assert_includes default_classes, Assistant::Function::GetRecurringTransactions
    assert_not_includes default_classes, Assistant::Function::GetInsights
    assert_not_includes default_classes, Assistant::Function::GetValuations

    preview_user = users(:family_admin)
    preview_user.update!(preferences: (preview_user.preferences || {}).merge("preview_features_enabled" => true))
    preview_classes = Assistant.function_classes(preview_user)

    assert_includes preview_classes, Assistant::Function::GetInsights
    assert_includes preview_classes, Assistant::Function::GetValuations
  end

  test "guest registry leaves out the tools that change categories and tags" do
    guest_classes = Assistant.function_classes(family_guest)
    # With preview features on, so a preview-gated tool in the list is offered
    # to the member and the comparison is about the guest rule alone.
    member = users(:family_admin)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    member_classes = Assistant.function_classes(member)

    Assistant::FAMILY_CONFIG_FUNCTION_CLASSES.each do |fn_class|
      assert_not_includes guest_classes, fn_class
      assert_includes member_classes, fn_class
    end
    assert_includes guest_classes, Assistant::Function::GetCategories
  end

  test "guest registry leaves out the rule write tools" do
    guest_classes = Assistant.function_classes(family_guest)
    admin_classes = Assistant.function_classes(users(:family_admin))

    [
      Assistant::Function::CreateRule,
      Assistant::Function::UpdateRule,
      Assistant::Function::ApplyRule,
      Assistant::Function::PreviewRule
    ].each do |fn_class|
      assert_includes admin_classes, fn_class
      assert_not_includes guest_classes, fn_class
    end
  end

  test "guest registry keeps the rule read tools" do
    guest_classes = Assistant.function_classes(family_guest)

    assert_includes guest_classes, Assistant::Function::GetRules
    assert_includes guest_classes, Assistant::Function::GetRuleOptions
  end

  setup do
    @chat = chats(:two)
    @message = @chat.messages.create!(
      type: "UserMessage",
      content: "What is my net worth?",
      ai_model: "gpt-4.1"
    )
    @assistant = Assistant.for_chat(@chat)
    @provider = mock
    @expected_session_id = @chat.id.to_s
    @expected_user_identifier = ::Digest::SHA256.hexdigest(@chat.user_id.to_s)
    @expected_conversation_history = [
      { role: "user", content: "Can you help me understand my spending habits?" },
      { role: "user", content: "What is my net worth?" }
    ]
  end

  test "errors get added to chat" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    error = StandardError.new("test error")
    @provider.expects(:chat_response).returns(provider_error_response(error))

    @chat.expects(:add_error).with(error).once

    assert_no_difference "AssistantMessage.count"  do
      @assistant.respond_to(@message)
    end
  end

  test "handles missing provider gracefully with helpful error message" do
    # Simulate no provider configured (returns nil)
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(nil)

    # Mock the registry to return empty providers
    mock_registry = mock("registry")
    mock_registry.stubs(:providers).returns([])
    @assistant.stubs(:registry).returns(mock_registry)

    @chat.expects(:add_error).with do |error|
      assert_includes error.message, "No LLM provider configured that supports model 'gpt-4.1'"
      assert_includes error.message, "Please configure an LLM provider (e.g., OpenAI) in settings."
      true
    end

    assert_no_difference "AssistantMessage.count" do
      @assistant.respond_to(@message)
    end
  end

  test "shows available providers in error message when model not supported" do
    # Simulate provider exists but doesn't support the model
    @assistant.expects(:get_model_provider).with("claude-3").returns(nil)

    # Create mock provider
    mock_provider = mock("openai_provider")
    mock_provider.stubs(:provider_name).returns("OpenAI")
    mock_provider.stubs(:supported_models_description).returns("models starting with: gpt-4, gpt-5, o1, o3")

    # Mock the registry to return the provider
    mock_registry = mock("registry")
    mock_registry.stubs(:providers).returns([ mock_provider ])
    @assistant.stubs(:registry).returns(mock_registry)

    # Update message to use unsupported model
    @message.update!(ai_model: "claude-3")

    @chat.expects(:add_error).with do |error|
      assert_includes error.message, "No LLM provider configured that supports model 'claude-3'"
      assert_includes error.message, "Available providers:"
      assert_includes error.message, "OpenAI: models starting with: gpt-4, gpt-5, o1, o3"
      assert_includes error.message, "Use a supported model from the list above"
      true
    end

    assert_no_difference "AssistantMessage.count" do
      @assistant.respond_to(@message)
    end
  end

  test "responds to basic prompt" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    text_chunks = [
      provider_text_chunk("I do not "),
      provider_text_chunk("have the information "),
      provider_text_chunk("to answer that question")
    ]

    response_chunk = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [ provider_message(id: "1", text: text_chunks.join) ],
      function_requests: []
    )

    response = provider_success_response(response_chunk.data)

    @provider.expects(:chat_response).with do |message, **options|
      assert_equal @expected_session_id, options[:session_id]
      assert_equal @expected_user_identifier, options[:user_identifier]
      assert_equal @expected_conversation_history, options[:messages]
      text_chunks.each do |text_chunk|
        options[:streamer].call(text_chunk)
      end

      options[:streamer].call(response_chunk)
      true
    end.returns(response)

    assert_difference "AssistantMessage.count", 1 do
      @assistant.respond_to(@message)
      message = @chat.messages.ordered.where(type: "AssistantMessage").last
      assert_equal "I do not have the information to answer that question", message.content
      assert_equal 0, message.tool_calls.size
    end
  end

  test "responds with tool function calls" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once

    Assistant::Function::GetAccounts.any_instance.stubs(:call).returns("test value").once

    call1_response_chunk = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "1", call_id: "1", function_name: "get_accounts", function_args: "{}")
      ]
    )

    call2_text_chunks = [
      provider_text_chunk("Your net worth is "),
      provider_text_chunk("$124,200")
    ]

    call2_response_chunk = provider_response_chunk(
      id: "2",
      model: "gpt-4.1",
      messages: [ provider_message(id: "1", text: call2_text_chunks.join) ],
      function_requests: []
    )

    expect_provider_rounds(
      [ call1_response_chunk ],
      [ *call2_text_chunks, call2_response_chunk ]
    )

    assert_difference "AssistantMessage.count", 1 do
      @assistant.respond_to(@message)
      message = @chat.messages.ordered.where(type: "AssistantMessage").last
      assert_equal "complete", message.status
      assert_equal "Your net worth is $124,200", message.content
      assert_equal 1, message.tool_calls.size
    end
  end

  test "responds after multiple rounds of tool calls" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once
    @provider.stubs(:supports_responses_endpoint?).returns(false)

    Assistant::Function::GetAccounts.any_instance.stubs(:call).returns("accounts").twice
    Assistant::Function::GetIncomeStatement.any_instance.stubs(:call).returns("income").once

    first_tools = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "1", call_id: "1", function_name: "get_accounts", function_args: "{}")
      ]
    )
    second_tools = provider_response_chunk(
      id: "2",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "2", call_id: "2", function_name: "get_income_statement", function_args: "{}"),
        provider_function_request(id: "2", call_id: "3", function_name: "get_accounts", function_args: "{}")
      ]
    )
    final_text = provider_text_chunk("Final answer.")
    final_response = provider_response_chunk(
      id: "3",
      model: "gpt-4.1",
      messages: [ provider_message(id: "3", text: final_text.data) ],
      function_requests: []
    )

    expect_provider_rounds(
      [ first_tools ],
      [ second_tools ],
      [ final_text, final_response ],
      expected_function_result_ids: [ [], [ "1" ], [ "1", "2", "3" ] ],
      expected_function_result_rounds: [ [], [ 1 ], [ 1, 2, 2 ] ]
    )

    assert_difference "AssistantMessage.count", 1 do
      @assistant.respond_to(@message)
    end

    response = @chat.messages.ordered.where(type: "AssistantMessage").last
    assert_equal "complete", response.status
    assert_equal "Final answer.", response.content
    assert_equal [ "get_accounts", "get_accounts", "get_income_statement" ],
                 response.tool_calls.map(&:function_name).sort
  end

  test "keeps earlier text when the final tool follow-up is empty" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once
    Assistant::Function::GetAccounts.any_instance.stubs(:call).returns("accounts").once

    partial_text = provider_text_chunk("I found your accounts.")
    tools_with_text = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [ provider_message(id: "1", text: partial_text.data) ],
      function_requests: [
        provider_function_request(id: "1", call_id: "1", function_name: "get_accounts", function_args: "{}")
      ]
    )
    empty_follow_up = provider_response_chunk(
      id: "2",
      model: "gpt-4.1",
      messages: [],
      function_requests: []
    )

    expect_provider_rounds(
      [ partial_text, tools_with_text ],
      [ empty_follow_up ]
    )

    @assistant.respond_to(@message)

    response = @chat.messages.ordered.where(type: "AssistantMessage").last
    assert_equal "complete", response.status
    assert_equal "I found your accounts.", response.content
    assert_equal 1, response.tool_calls.size
  end

  test "keeps the tool calls that ran when the tool-call limit is exceeded" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once
    Assistant::Function::GetAccounts.any_instance.stubs(:call).returns("accounts").once

    first_tools = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "1", call_id: "1", function_name: "get_accounts", function_args: "{}")
      ]
    )
    second_tools = provider_response_chunk(
      id: "2",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "2", call_id: "2", function_name: "get_accounts", function_args: "{}")
      ]
    )

    expect_provider_rounds([ first_tools ], [ second_tools ])
    pending = AssistantMessage.create!(chat: @chat, content: "", ai_model: @message.ai_model, status: :pending)

    with_env_overrides("ASSISTANT_MAX_TOOL_CALL_ITERATIONS" => "1") do
      @assistant.respond_to(@message, assistant_message: pending)
    end

    assert_equal "failed", pending.reload.status
    assert_equal [ "get_accounts" ], pending.tool_calls.map(&:function_name)
    assert_includes @chat.reload.technical_error_message, "tool-call limit"
  end

  test "cleans up the pending message when the model returns no text or tools" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once

    empty_response = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [],
      function_requests: []
    )

    expect_provider_rounds([ empty_response ])
    pending = AssistantMessage.create!(chat: @chat, content: "", ai_model: @message.ai_model, status: :pending)

    @assistant.respond_to(@message, assistant_message: pending)

    assert_not AssistantMessage.exists?(pending.id)
    assert_includes @chat.reload.technical_error_message, "neither text nor tool calls"
  end

  test "for_chat returns Builtin by default" do
    assert_instance_of Assistant::Builtin, Assistant.for_chat(@chat)
  end

  test "available_types includes builtin and external" do
    assert_includes Assistant.available_types, "builtin"
    assert_includes Assistant.available_types, "external"
  end

  test "for_chat returns External when family assistant_type is external" do
    @chat.user.family.update!(assistant_type: "external")
    assert_instance_of Assistant::External, Assistant.for_chat(@chat)
  end

  test "ASSISTANT_TYPE env override forces external regardless of DB value" do
    assert_equal "builtin", @chat.user.family.assistant_type

    with_env_overrides("ASSISTANT_TYPE" => "external") do
      assert_instance_of Assistant::External, Assistant.for_chat(@chat)
    end

    assert_instance_of Assistant::Builtin, Assistant.for_chat(@chat)
  end

  test "external assistant responds with streamed text" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    sse_body = <<~SSE
      data: {"choices":[{"delta":{"content":"Your net worth"}}],"model":"ext-agent:main"}

      data: {"choices":[{"delta":{"content":" is $124,200."}}],"model":"ext-agent:main"}

      data: [DONE]

    SSE

    mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant_message = pending_assistant_message

      assert_no_difference "AssistantMessage.count" do
        assistant.respond_to(@message, assistant_message: assistant_message)
      end

      response_msg = assistant_message.reload
      assert_equal "Your net worth is $124,200.", response_msg.content
      assert_equal "ext-agent:main", response_msg.ai_model
    end
  end

  test "external assistant adds error when not configured" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => nil,
      "EXTERNAL_ASSISTANT_TOKEN" => nil,
      "EXTERNAL_ASSISTANT_MODEL" => nil
    ) do
      # Ensure Settings are also cleared to avoid test pollution from
      # other tests that may have set these values in the same process.
      Setting.external_assistant_url = nil
      Setting.external_assistant_token = nil
      Setting.clear_cache

      assert_no_difference "AssistantMessage.count" do
        assistant.respond_to(@message)
      end

      @chat.reload
      assert @chat.error.present?
      assert_includes @chat.error, "not configured"
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
  end

  test "external assistant adds error on connection failure" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    Net::HTTP.any_instance.stubs(:request).raises(Errno::ECONNREFUSED, "Connection refused")
    # Skip the real 1s/2s retry backoff sleeps
    Assistant::External::Client.any_instance.stubs(:sleep)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assert_no_difference "AssistantMessage.count" do
        assistant.respond_to(@message)
      end

      @chat.reload
      assert @chat.error.present?
    end
  end

  test "external assistant handles empty response gracefully" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    sse_body = <<~SSE
      data: {"choices":[{"delta":{"role":"assistant"}}],"model":"ext-agent:main"}

      data: {"choices":[{"delta":{}}],"model":"ext-agent:main"}

      data: [DONE]

    SSE

    mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assert_no_difference "AssistantMessage.count" do
        assistant.respond_to(@message)
      end

      @chat.reload
      assert @chat.error.present?
      assert_includes @chat.error, "empty response"
    end
  end

  test "external assistant sends conversation history" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    AssistantMessage.create!(chat: @chat, content: "I can help with that.", ai_model: "external")

    sse_body = "data: {\"choices\":[{\"delta\":{\"content\":\"Sure!\"}}],\"model\":\"m\"}\n\ndata: [DONE]\n\n"
    capture = mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant.respond_to(@message)

      body = JSON.parse(capture[0].body)
      messages = body["messages"]

      assert messages.size >= 2
      assert_equal "user", messages.first["role"]
    end
  end

  test "full external assistant flow: config check, stream, save, error recovery" do
    @chat.user.family.update!(assistant_type: "external")

    # Phase 1: Without config, errors gracefully
    with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil, "EXTERNAL_ASSISTANT_MODEL" => nil) do
      Setting.external_assistant_url = nil
      Setting.external_assistant_token = nil
      Setting.clear_cache

      assistant = Assistant::External.new(@chat)
      assistant.respond_to(@message)
      @chat.reload
      assert @chat.error.present?
    end

    # Phase 2: With config, streams response
    @chat.update!(error: nil)

    sse_body = <<~SSE
      data: {"choices":[{"delta":{"content":"Based on your accounts, "}}],"model":"ext-agent:main"}

      data: {"choices":[{"delta":{"content":"your net worth is $50,000."}}],"model":"ext-agent:main"}

      data: [DONE]

    SSE

    mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant = Assistant::External.new(@chat)
      assistant_message = pending_assistant_message
      assistant.respond_to(@message, assistant_message: assistant_message)

      @chat.reload
      assert_nil @chat.error

      response = assistant_message.reload
      assert_equal "Based on your accounts, your net worth is $50,000.", response.content
      assert_equal "ext-agent:main", response.ai_model
    end
  end

  test "ASSISTANT_TYPE env override with unknown value falls back to builtin" do
    with_env_overrides("ASSISTANT_TYPE" => "nonexistent") do
      assert_instance_of Assistant::Builtin, Assistant.for_chat(@chat)
    end
  end

  test "external assistant sets user identifier with family_id" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    sse_body = "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}],\"model\":\"m\"}\n\ndata: [DONE]\n\n"
    capture = mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant.respond_to(@message)

      body = JSON.parse(capture[0].body)
      assert_equal "sure-family-#{@chat.user.family_id}", body["user"]
    end
  end

  test "external assistant updates ai_model from SSE response model field" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    sse_body = "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}],\"model\":\"ext-agent:custom\"}\n\ndata: [DONE]\n\n"
    mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant_message = pending_assistant_message
      assistant.respond_to(@message, assistant_message: assistant_message)

      response = assistant_message.reload
      assert_equal "ext-agent:custom", response.ai_model
    end
  end

  test "for_chat raises when chat is blank" do
    assert_raises(Assistant::Error) { Assistant.for_chat(nil) }
  end

  test "builtin demotes a partially-streamed assistant message to failed on error" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    boom = StandardError.new("boom mid-stream")

    @provider.expects(:chat_response).with do |_prompt, **options|
      # Simulate a partial text chunk landing before the error propagates.
      options[:streamer].call(provider_text_chunk("partial tokens "))
      true
    end.returns(provider_error_response(boom))

    @assistant.respond_to(@message)

    partial = @chat.messages.where(type: "AssistantMessage").order(:created_at).last
    assert partial.present?, "partial assistant message should be persisted"
    assert_equal "failed", partial.status
    assert_equal "partial tokens ", partial.content
  end

  test "conversation_history excludes failed and pending messages" do
    # Add a failed assistant turn; it must NOT leak into history.
    AssistantMessage.create!(
      chat: @chat,
      content: "partial error response",
      ai_model: "gpt-4.1",
      status: "failed"
    )

    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    captured_history = nil
    @provider.expects(:chat_response).with do |_prompt, **options|
      captured_history = options[:messages]
      options[:streamer].call(
        provider_response_chunk(id: "1", model: "gpt-4.1", messages: [ provider_message(id: "1", text: "ok") ], function_requests: [])
      )
      true
    end.returns(provider_success_response(
      provider_response_chunk(id: "1", model: "gpt-4.1", messages: [ provider_message(id: "1", text: "ok") ], function_requests: []).data
    ))

    @assistant.respond_to(@message)

    contents = captured_history.map { |m| m[:content] }
    assert_not_includes contents, "partial error response"
  end

  test "conversation_history serializes assistant tool_calls with paired tool result" do
    assistant_msg = AssistantMessage.create!(
      chat: @chat,
      content: "Looking that up",
      ai_model: "gpt-4.1",
      status: "complete"
    )

    ToolCall::Function.create!(
      message: assistant_msg,
      provider_id: "call_abc",
      provider_call_id: "call_abc",
      function_name: "get_net_worth",
      function_arguments: { foo: "bar" },
      function_result: { amount: 1000, currency: "USD" }
    )

    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    captured_history = nil
    @provider.expects(:chat_response).with do |_prompt, **options|
      captured_history = options[:messages]
      options[:streamer].call(
        provider_response_chunk(id: "1", model: "gpt-4.1", messages: [ provider_message(id: "1", text: "ok") ], function_requests: [])
      )
      true
    end.returns(provider_success_response(
      provider_response_chunk(id: "1", model: "gpt-4.1", messages: [ provider_message(id: "1", text: "ok") ], function_requests: []).data
    ))

    @assistant.respond_to(@message)

    tool_call_entry = captured_history.find { |m| m[:role] == "assistant" && m[:tool_calls].present? }
    tool_result_entry = captured_history.find { |m| m[:role] == "tool" }

    assert_not_nil tool_call_entry, "tool_call message missing from history"
    assert_not_nil tool_result_entry, "tool_result message missing from history"
    assert_equal "call_abc", tool_call_entry[:tool_calls].first[:id]
    assert_equal "call_abc", tool_result_entry[:tool_call_id]
    assert_not tool_result_entry.key?(:name), "tool messages must not carry the deprecated `name` field"
  end

  # A reply that failed after running tools. ScriptedModel plays a model that
  # calls each planned tool round until it sees that round's results, so any
  # request that leaves the stored results out makes it run the tools again.
  %i[chat_completions anthropic responses].each do |api|
    test "retry after a failed follow-up does not run the tool again (#{api})" do
      model = use_scripted_model(api: api, plan: [ [ "create_tag" ] ], failures: { 2 => :error })
      Assistant::Function::CreateTag.any_instance.expects(:call).once.returns({ success: true })

      perform_enqueued_jobs
      failed = last_reply
      assert_equal "failed", failed.status
      assert_equal [ "create_tag" ], failed.tool_calls.map(&:function_name)

      @chat.reload.retry_last_message!
      perform_enqueued_jobs

      assert_equal "Done.", last_reply.content
      assert_equal "complete", last_reply.status
      assert_equal [ "create_tag" ], failed.reload.tool_calls.map(&:function_name)
      assert_nil @chat.reload.error
      assert_sees_tool_result model.requests.last, "call_1_0", after: @message.content, prompt: nil
    end

    test "a new message after a failed follow-up does not run the tool again (#{api})" do
      model = use_scripted_model(api: api, plan: [ [ "create_tag" ] ], failures: { 2 => :error })
      Assistant::Function::CreateTag.any_instance.expects(:call).once.returns({ success: true })

      perform_enqueued_jobs
      assert_equal "failed", last_reply.status

      @chat.messages.create!(type: "UserMessage", content: "Did it work?", ai_model: "gpt-4.1")
      perform_enqueued_jobs

      assert_equal "Done.", last_reply.content
      assert_sees_tool_result model.requests.last, "call_1_0", after: @message.content, prompt: "Did it work?"
    end

    test "retry after several tool rounds runs none of them again (#{api})" do
      model = use_scripted_model(api: api, plan: [ [ "create_tag" ], [ "get_tags", "get_accounts" ] ], failures: { 3 => :error })
      Assistant::Function::CreateTag.any_instance.expects(:call).once.returns({ success: true })
      Assistant::Function::GetTags.any_instance.expects(:call).once.returns({ tags: [] })
      Assistant::Function::GetAccounts.any_instance.expects(:call).once.returns({ accounts: [] })

      perform_enqueued_jobs
      @chat.reload.retry_last_message!
      perform_enqueued_jobs

      assert_equal "Done.", last_reply.content
      if api == :responses
        assert_equal "resp_2", model.requests.last[:previous_response_id]
        assert_equal %w[call_2_0 call_2_1], model.requests.last[:function_results].map { |result| result[:call_id] }
      else
        assert_equal %w[call_1_0 call_2_0 call_2_1], model.requests.last[:visible_call_ids]
      end
    end

    test "retry after a stream that broke mid-answer does not run the tool again (#{api})" do
      use_scripted_model(api: api, plan: [ [ "create_tag" ] ], failures: { 2 => :partial })
      Assistant::Function::CreateTag.any_instance.expects(:call).once.returns({ success: true })

      perform_enqueued_jobs
      assert_equal "Half an ans", last_reply.content
      assert_equal "failed", last_reply.status

      @chat.reload.retry_last_message!
      perform_enqueued_jobs

      assert_equal "Done.", last_reply.content
    end

    test "a second retry after one that broke mid-answer still does not run the tool again (#{api})" do
      model = use_scripted_model(api: api, plan: [ [ "create_tag" ] ], failures: { 2 => :error, 3 => :partial })
      Assistant::Function::CreateTag.any_instance.expects(:call).once.returns({ success: true })

      perform_enqueued_jobs
      @chat.reload.retry_last_message!
      perform_enqueued_jobs
      assert_equal "Half an ans", last_reply.content
      assert_equal "failed", last_reply.status

      @chat.reload.retry_last_message!
      perform_enqueued_jobs

      assert_equal "Done.", last_reply.content
      assert_sees_tool_result model.requests.last, "call_1_0", after: @message.content, prompt: nil
    end
  end

  test "a new message after a failed follow-up does not run the tool again when the history is trimmed" do
    model = use_scripted_model(api: :chat_completions, plan: [ [ "create_tag" ] ], failures: { 2 => :error }, history_tokens: 50)
    Assistant::Function::CreateTag.any_instance.expects(:call).once.returns({ success: true, tags: "groceries " * 400 })

    perform_enqueued_jobs
    @chat.messages.create!(type: "UserMessage", content: "Did it work?", ai_model: "gpt-4.1")
    perform_enqueued_jobs

    assert_equal "Done.", last_reply.content
    assert_sees_tool_result model.requests.last, "call_1_0", after: @message.content, prompt: "Did it work?"
  end

  %i[chat_completions anthropic].each do |api|
    test "a reply answers its own prompt when another message arrives before it runs (#{api})" do
      model = use_scripted_model(api: api, plan: [])
      @chat.messages.create!(type: "UserMessage", content: "And my debts?", ai_model: "gpt-4.1")

      perform_enqueued_jobs

      first_request, second_request = model.requests
      assert_equal @message.content, first_request[:transcript].last
      assert_equal "And my debts?", second_request[:transcript].last
    end
  end

  test "a new message on the Responses API does not continue a chain another provider started" do
    anthropic = ScriptedModel.new(api: :anthropic, plan: [ [ "create_tag" ] ], failures: { 2 => :error })
    responses = ScriptedModel.new(api: :responses, plan: [])
    Assistant::Builtin.any_instance.stubs(:get_model_provider).with("claude-sonnet-4-5").returns(anthropic)
    Assistant::Builtin.any_instance.stubs(:get_model_provider).with("gpt-4.1").returns(responses)
    Assistant::Function::CreateTag.any_instance.stubs(:call).returns({ success: true })

    clear_enqueued_jobs
    @chat.messages.where(type: "AssistantMessage").destroy_all
    @chat.messages.create!(type: "UserMessage", content: "Tag my groceries", ai_model: "claude-sonnet-4-5")
    perform_enqueued_jobs
    assert_equal "failed", @chat.messages.where(type: "AssistantMessage").order(:created_at).last.status

    @chat.messages.create!(type: "UserMessage", content: "Did it work?", ai_model: "gpt-4.1")
    perform_enqueued_jobs

    assert_equal "Done.", @chat.messages.where(type: "AssistantMessage").order(:created_at).last.content
    assert_nil responses.requests.last[:previous_response_id]
  end

  test "a failed reply's partial text stays out of the history" do
    model = use_scripted_model(api: :chat_completions, plan: [ [ "create_tag" ] ], failures: { 2 => :partial })
    Assistant::Function::CreateTag.any_instance.stubs(:call).returns({ success: true })

    perform_enqueued_jobs
    @chat.reload.retry_last_message!
    perform_enqueued_jobs

    assert_not_includes model.requests.last[:messages].map { |entry| entry[:content] }, "Half an ans"
  end

  test "retry starts the turn over when it failed before any tool ran" do
    model = use_scripted_model(api: :chat_completions, plan: [ [ "create_tag" ] ], failures: { 1 => :error })
    Assistant::Function::CreateTag.any_instance.expects(:call).once.returns({ success: true })

    perform_enqueued_jobs
    assert_nil last_reply

    @chat.reload.retry_last_message!
    perform_enqueued_jobs

    assert_equal "Done.", last_reply.content
    assert_empty model.requests.second[:visible_call_ids]
  end

  test "retry after a stream that broke without tools asks again" do
    use_scripted_model(api: :chat_completions, plan: [], failures: { 1 => :partial })

    perform_enqueued_jobs
    assert_equal "failed", last_reply.status

    @chat.reload.retry_last_message!
    perform_enqueued_jobs

    assert_equal "Done.", last_reply.content
  end

  # Which built-in provider chat uses (Assistant.builtin_provider), over Provider::Registry's factories.
  test "Assistant.builtin_provider returns openai by default" do
    openai = mock("openai")
    Provider::Registry.stubs(:openai).returns(openai)
    Provider::Registry.stubs(:anthropic).returns(mock("anthropic"))
    Setting.stubs(:llm_provider).returns("openai")

    assert_same openai, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider returns anthropic when selected" do
    anthropic = mock("anthropic")
    Provider::Registry.stubs(:openai).returns(mock("openai"))
    Provider::Registry.stubs(:anthropic).returns(anthropic)
    Setting.stubs(:llm_provider).returns("anthropic")

    assert_same anthropic, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider falls back to the configured provider when the selected one is unconfigured" do
    openai = mock("openai")
    Provider::Registry.stubs(:openai).returns(openai)
    Provider::Registry.stubs(:anthropic).returns(nil)
    Setting.stubs(:llm_provider).returns("anthropic")

    assert_same openai, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider follows LLM_PROVIDER over a stored choice" do
    original = Setting.raw_llm_provider
    Setting.llm_provider = "openai"
    anthropic = mock("anthropic")
    Provider::Registry.stubs(:openai).returns(mock("openai"))
    Provider::Registry.stubs(:anthropic).returns(anthropic)

    with_env_overrides("LLM_PROVIDER" => "anthropic") do
      assert_same anthropic, Assistant.builtin_provider
    end
  ensure
    Setting.llm_provider = original
  end

  test "Assistant.builtin_provider returns nil when no provider is configured" do
    Provider::Registry.stubs(:openai).returns(nil)
    Provider::Registry.stubs(:anthropic).returns(nil)
    Setting.stubs(:llm_provider).returns("openai")

    assert_nil Assistant.builtin_provider
  end

  private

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

    def pending_assistant_message
      @chat.messages.where(type: "AssistantMessage", status: "pending").order(:created_at).last
    end

    def provider_function_request(id:, call_id:, function_name:, function_args:)
      Provider::LlmConcept::ChatFunctionRequest.new(
        id: id,
        call_id: call_id,
        function_name: function_name,
        function_args: function_args
      )
    end

    def provider_message(id:, text:)
      Provider::LlmConcept::ChatMessage.new(id: id, output_text: text)
    end

    def provider_text_chunk(text)
      Provider::LlmConcept::ChatStreamChunk.new(type: "output_text", data: text, usage: nil)
    end

    def provider_response_chunk(id:, model:, messages:, function_requests:, usage: nil)
      Provider::LlmConcept::ChatStreamChunk.new(
        type: "response",
        data: Provider::LlmConcept::ChatResponse.new(
          id: id,
          model: model,
          messages: messages,
          function_requests: function_requests
        ),
        usage: usage
      )
    end

    def expect_provider_rounds(*rounds, expected_function_result_ids: nil, expected_function_result_rounds: nil)
      queued_rounds = rounds.dup
      queued_result_ids = expected_function_result_ids&.dup
      queued_result_rounds = expected_function_result_rounds&.dup
      responses = rounds.map do |chunks|
        response_chunk = chunks.find { |chunk| chunk.type == "response" }
        provider_success_response(response_chunk.data)
      end

      @provider.expects(:chat_response).times(rounds.length).with do |_message, **options|
        assert_equal @expected_session_id, options[:session_id]
        assert_equal @expected_user_identifier, options[:user_identifier]
        assert_equal @expected_conversation_history, options[:messages]
        if queued_result_ids
          assert_equal queued_result_ids.shift, options[:function_results].map { |result| result[:call_id] }
        end
        if queued_result_rounds
          assert_equal queued_result_rounds.shift, options[:function_results].map { |result| result[:round] }
        end
        chunks = queued_rounds.shift
        chunks.each { |chunk| options[:streamer].call(chunk) }
        true
      end.returns(*responses)
    end

    def last_reply
      @chat.messages.where(type: "AssistantMessage").where("created_at > ?", @message.created_at).order(:created_at).last
    end

    def use_scripted_model(**options)
      ScriptedModel.new(**options).tap do |model|
        Assistant::Builtin.any_instance.stubs(:get_model_provider).returns(model)
      end
    end

    # The request shows the tool result, and shows it after the question that
    # led to the call. `prompt` is what the Responses API gets as new input.
    def assert_sees_tool_result(request, call_id, after:, prompt:)
      if request[:api] == :responses
        assert_equal "resp_1", request[:previous_response_id]
        assert_equal [ call_id ], request[:function_results].map { |result| result[:call_id] }
        prompt.nil? ? assert_nil(request[:prompt]) : assert_equal(prompt, request[:prompt])
      else
        assert_includes request[:visible_call_ids], call_id
        transcript = request[:transcript]
        assert_equal 1, transcript.count(after), "the question is sent once"
        assert_operator transcript.index(after), :<, transcript.index("result:#{call_id}")
        if prompt
          assert_equal 1, transcript.count(prompt)
          assert_operator transcript.index("result:#{call_id}"), :<, transcript.index(prompt)
        end
      end
    end

    # A model that calls the next planned tool round until the request shows a
    # result of every earlier round, then answers "Done.". `api` picks what it
    # reads, as the real APIs would:
    # - :chat_completions, the OpenAI-shaped `messages`;
    # - :anthropic, what Provider::Anthropic::MessageFormatter builds, checking
    #   that every tool_result follows its tool_use;
    # - :responses, the server-side chain: a request names a previous response
    #   and must send exactly the outputs of the tools that response asked for.
    # `failures` maps a request number to :error, or :partial (text, then error).
    # `history_tokens` trims the OpenAI-shaped history to that budget.
    class ScriptedModel
      include ProviderTestHelper

      attr_reader :requests

      def initialize(api:, plan:, failures: {}, history_tokens: nil)
        @api = api
        @plan = plan
        @failures = failures
        @history_tokens = history_tokens
        @requests = []
        @rounds = []
        @responses = {}
      end

      def supports_responses_endpoint?
        @api == :responses
      end

      def supports_model?(model)
        model.start_with?(@api == :anthropic ? "claude" : "gpt")
      end

      def chat_response(prompt, function_results:, previous_response_id:, streamer:, messages:, conversation_history:, **)
        # As Provider::Openai#build_generic_messages trims the history of a small-context model.
        messages = Assistant::HistoryTrimmer.new(messages, max_tokens: @history_tokens).call if @history_tokens
        request = { api: @api, prompt: prompt, function_results: function_results, previous_response_id: previous_response_id,
                    messages: messages }
        @requests << request
        number = @requests.size

        rounds_done =
          if @api == :responses
            chain_rounds(function_results, previous_response_id)
          else
            transcript = @api == :anthropic ? anthropic_transcript(prompt, conversation_history, function_results) : openai_transcript(messages, function_results)
            request[:transcript] = transcript
            request[:visible_call_ids] = transcript.filter_map { |entry| entry.delete_prefix("result:") if entry.start_with?("result:") }
            @rounds.take_while { |call_ids| (call_ids & request[:visible_call_ids]).any? }.size
          end
        return provider_error_response(StandardError.new("No tool output found for function call")) if rounds_done.nil?

        case @failures[number]
        when :error
          return provider_error_response(StandardError.new("503 Service Unavailable"))
        when :partial
          streamer.call(text_chunk("Half an ans"))
          return provider_error_response(StandardError.new("stream closed"))
        end

        id = "resp_#{number}"
        if rounds_done < @plan.size
          calls = @plan[rounds_done].each_with_index.map do |name, index|
            Provider::LlmConcept::ChatFunctionRequest.new(id: "fc_#{number}_#{index}", call_id: "call_#{number}_#{index}",
                                                          function_name: name, function_args: "{}")
          end
          @rounds[rounds_done] = calls.map(&:call_id)
          @responses[id] = { done: rounds_done, call_ids: calls.map(&:call_id) }
          respond(id, messages: [], function_requests: calls)
        else
          @responses[id] = { done: rounds_done, call_ids: [] }
          streamer.call(text_chunk("Done."))
          respond(id, messages: [ Provider::LlmConcept::ChatMessage.new(id: id, output_text: "Done.") ], function_requests: [])
        end
      end

      private
        # Tool rounds done in the chain the request continues, or nil for a
        # request the Responses API would reject.
        def chain_rounds(function_results, previous_response_id)
          output_ids = function_results.map { |result| result[:call_id] }
          previous = @responses[previous_response_id]
          return (output_ids.empty? ? 0 : nil) if previous.nil?
          return (output_ids.empty? ? previous[:done] : nil) if previous[:call_ids].empty?
          return nil unless output_ids == previous[:call_ids]

          previous[:done] + 1
        end

        # Flattens a request to user texts and "call:"/"result:" markers.
        def openai_transcript(messages, function_results)
          entries = messages.flat_map do |entry|
            case entry[:role]
            when "tool" then [ "result:#{entry[:tool_call_id]}" ]
            when "assistant" then Array(entry[:tool_calls]).map { |call| "call:#{call[:id]}" }
            else [ entry[:content] ]
            end
          end
          entries + function_results.flat_map { |result| [ "call:#{result[:call_id]}", "result:#{result[:call_id]}" ] }
        end

        def anthropic_transcript(prompt, conversation_history, function_results)
          built = Provider::Anthropic::MessageFormatter.new(prompt: prompt, conversation_history: conversation_history,
                                                            function_results: function_results).build
          asked = []
          built.flat_map do |entry|
            blocks = entry[:content].is_a?(String) ? [ { type: "text", text: entry[:content] } ] : entry[:content]
            blocks.map do |block|
              case block[:type]
              when "tool_use"
                asked << block[:id]
                "call:#{block[:id]}"
              when "tool_result"
                raise "tool_result #{block[:tool_use_id]} without its tool_use" unless asked.include?(block[:tool_use_id])
                "result:#{block[:tool_use_id]}"
              else block[:text]
              end
            end
          end
        end

        def text_chunk(text)
          Provider::LlmConcept::ChatStreamChunk.new(type: "output_text", data: text, usage: nil)
        end

        def respond(id, messages:, function_requests:)
          provider_success_response(
            Provider::LlmConcept::ChatResponse.new(id: id, model: "gpt-4.1", messages: messages, function_requests: function_requests)
          )
        end
    end
end
