require "test_helper"

class ChatCleanerJobTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @old = @user.chats.create!(title: "Old", created_at: 40.days.ago)
    @old.messages.create!(role: "user", content: "Hi", created_at: 40.days.ago)
  end

  teardown { Setting.chat_retention_days = 0 }

  test "keeps every chat by default" do
    assert_no_difference "Chat.count" do
      ChatCleanerJob.perform_now
    end
  end

  test "deletes a chat nobody wrote in for the set number of days, with its rows" do
    Setting.chat_retention_days = 30
    chat = chats(:one)
    tool_call = ruby_llm_tool_calls(:chat1_get_accounts)
    chat.update_columns(created_at: 40.days.ago)
    @user.update!(last_viewed_chat: chat)
    usage = RubyLLM::ActiveRecord::Usage.create!(owner: @user.family, chat:, operation: "chat", provider: "openai", model: "gpt-4.1", status: "succeeded")
    cost = @user.family.llm_usages.create!(provider: "openai", model: "gpt-4.1", operation: "chat", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2)

    ChatCleanerJob.perform_now

    assert_not Chat.exists?(chat.id)
    assert_not Chat.exists?(@old.id)
    assert_not Message.exists?(chat_id: [ chat.id, @old.id ])
    assert_not RubyLLM::ActiveRecord::ToolCall.exists?(tool_call.id)
    assert_not RubyLLM::ActiveRecord::Usage.exists?(usage.id)
    assert_nil @user.reload.last_viewed_chat_id
    assert LlmUsage.exists?(cost.id), "the usage history Sure shows is kept"
  end

  test "an old chat written in since stays" do
    Setting.chat_retention_days = 30
    @old.messages.create!(role: "user", content: "Back again")

    ChatCleanerJob.perform_now

    assert Chat.exists?(@old.id)
  end

  test "a chat a turn holds or a queued message waits in stays" do
    Setting.chat_retention_days = 30
    @old.update_columns(claim_token: "worker", claimed_until: 1.minute.from_now)
    queued = @user.chats.create!(title: "Queued", created_at: 40.days.ago)
    queued.ruby_llm_queued_messages.create!(content: "Still waiting", created_at: 40.days.ago)

    ChatCleanerJob.perform_now

    assert Chat.exists?(@old.id)
    assert Chat.exists?(queued.id)
  end

  test "a chat its owner deletes while the cleaner runs is skipped, and the rest still go" do
    Setting.chat_retention_days = 30
    other = @user.chats.create!(title: "Also old", created_at: 40.days.ago)
    other.messages.create!(role: "user", content: "Hi", created_at: 40.days.ago)
    # The first chat's lock finds its row gone, as when its owner deletes it after the batch was read.
    Chat.any_instance.stubs(:lock!).raises(ActiveRecord::RecordNotFound).then.returns(nil)

    assert_nothing_raised { ChatCleanerJob.perform_now }

    assert_equal 1, Chat.where(id: [ @old.id, other.id ]).count, "the second chat still went"
  end

  test "a chat whose claim ran out goes" do
    Setting.chat_retention_days = 30
    @old.update_columns(claim_token: "worker", claimed_until: 1.minute.ago, cancelled: true)

    ChatCleanerJob.perform_now

    assert_not Chat.exists?(@old.id)
  end
end
