require "test_helper"

class ChatResumeJobTest < ActiveJob::TestCase
  setup do
    @user = users(:family_admin)
    # Fixtures load with updated_at now, which on a chat with an old unanswered message reads as a
    # Retry just saved.
    Chat.update_all(updated_at: 1.year.ago)
  end

  test "answers a chat whose worker died mid-turn" do
    chat = chat_asked(2.minutes.ago)
    chat.update_columns(claim_token: "dead-worker", claimed_until: 1.minute.ago)

    assert_enqueued_with(job: ChatResponseJob, args: [ chat ]) { ChatResumeJob.perform_now }
  end

  test "tells the page a stopped turn whose worker died has stopped, without answering it" do
    chat = chat_asked(2.minutes.ago)
    chat.update_columns(claim_token: "dead-worker", claimed_until: 1.minute.ago, cancelled: true, reply_error: I18n.t("chat.errors.stopped"))

    statuses = status_broadcasts(chat) do
      assert_no_enqueued_jobs(only: ChatResponseJob) { ChatResumeJob.perform_now }
    end
    assert_includes statuses.sole.to_html, I18n.t("chat.errors.stopped")
    assert_nil chat.reload.claim_token
    assert_not chat.cancelled?

    assert_empty status_broadcasts(chat) { ChatResumeJob.perform_now }
  end

  test "tells a German page in German that its stopped turn has stopped" do
    chat = chat_asked(2.minutes.ago)
    chat.user.update!(locale: "de")
    chat.update_columns(claim_token: "dead-worker", claimed_until: 1.minute.ago, cancelled: true, reply_error: I18n.t("chat.errors.stopped", locale: :de))

    statuses = status_broadcasts(chat) { ChatResumeJob.perform_now }

    assert_includes statuses.sole.to_html, I18n.t("chats.status.retry", locale: :de)
  end

  test "a stopped turn still running is left alone" do
    chat = chat_asked(2.minutes.ago)
    chat.update_columns(claim_token: "live-worker", claimed_until: 30.seconds.from_now, cancelled: true, reply_error: I18n.t("chat.errors.stopped"))

    assert_empty status_broadcasts(chat) { ChatResumeJob.perform_now }
    assert_equal "live-worker", chat.reload.claim_token
  end

  test "answers a recent message whose job never ran, and nothing else" do
    lost = chat_asked(2.minutes.ago)
    chat_asked(10.seconds.ago)
    chat_asked(1.hour.ago)
    chat_asked(2.minutes.ago).update!(reply_error: "The reply failed.")
    chat_asked(2.minutes.ago).update_columns(claim_token: "busy", claimed_until: 1.minute.from_now)
    answered = chat_asked(3.minutes.ago)
    answered.messages.create!(role: "assistant", content: "Hello", created_at: 2.minutes.ago)

    ChatResumeJob.perform_now

    assert_equal [ lost ], enqueued_jobs.select { _1["job_class"] == "ChatResponseJob" }.map { GlobalID::Locator.locate(_1["arguments"].first["_aj_globalid"]) }
  end

  test "answers a message queued as a turn ended, whose job never ran" do
    chat = chat_asked(5.minutes.ago)
    chat.messages.create!(role: "assistant", content: "Hello", created_at: 4.minutes.ago)
    chat.ruby_llm_queued_messages.create!(content: "And my debts?", created_at: 2.minutes.ago)

    assert_enqueued_with(job: ChatResponseJob, args: [ chat ]) { ChatResumeJob.perform_now }
  end

  test "a message left unanswered too long offers Retry instead" do
    chat = chat_asked(1.hour.ago)

    ChatResumeJob.perform_now

    assert_equal I18n.t("chat.errors.default"), chat.reload.reply_error
    assert_no_enqueued_jobs only: ChatResponseJob
  end

  test "a message sent as an old one expires isn't given its error" do
    chat = chat_asked(1.hour.ago)
    # The message lands while the job is about to fail the chat.
    Chat.any_instance.stubs(:with_lock).with { chat.messages.create!(role: "user", content: "Still there?") }.yields

    ChatResumeJob.perform_now

    assert_nil chat.reload.reply_error
  end

  test "a Retry starts the wait again, so an old message isn't failed before its reply job runs" do
    chat = chat_asked(1.hour.ago)
    chat.update!(reply_error: "The reply failed.")
    chat.retry!

    assert_no_changes -> { chat.reload.reply_error } do
      ChatResumeJob.perform_now
    end
  end

  test "a Retry whose job never ran is answered again" do
    chat = chat_asked(30.minutes.ago)
    chat.update!(reply_error: "The reply failed.")
    chat.retry!
    chat.update_columns(updated_at: 2.minutes.ago)

    assert_enqueued_with(job: ChatResponseJob, args: [ chat ]) { ChatResumeJob.perform_now }
  end

  test "a retried round of tools whose job never ran is answered again" do
    chat = chat_asked(3.minutes.ago)
    round = chat.messages.create!(role: "assistant", content: nil, created_at: 3.minutes.ago)
    result = chat.messages.create!(role: "tool", content: "[]", created_at: 2.minutes.ago)
    RubyLLM::ActiveRecord::ToolCall.create!(message: round, result:, tool_call_id: "call_1", name: "get_accounts", arguments: {})
    chat.update_columns(updated_at: 2.minutes.ago)

    assert_enqueued_with(job: ChatResponseJob, args: [ chat ]) { ChatResumeJob.perform_now }
  end

  test "an answered chat isn't waiting, however recently it was saved" do
    chat = chat_asked(3.minutes.ago)
    chat.messages.create!(role: "assistant", content: "Hello", created_at: 2.minutes.ago)

    assert_no_enqueued_jobs(only: ChatResponseJob) { ChatResumeJob.perform_now }
  end

  private
    # Status updates sent while the block runs (Turbo's capture returns the stream's earlier ones too).
    def status_broadcasts(chat)
      earlier = capture_turbo_stream_broadcasts(chat).size
      capture_turbo_stream_broadcasts(chat) { yield }.drop(earlier).select { _1["target"] == chat.status_target }
    end

    def chat_asked(at)
      chat = @user.chats.create!(title: "Question", created_at: at, updated_at: at)
      chat.messages.create!(role: "user", content: "Hi", created_at: at)
      chat
    end
end
