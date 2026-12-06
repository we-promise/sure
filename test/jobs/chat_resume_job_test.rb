require "test_helper"

class ChatResumeJobTest < ActiveJob::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "answers a chat whose worker died mid-turn" do
    chat = chat_asked(2.minutes.ago)
    chat.update_columns(claim_token: "dead-worker", claimed_until: 1.minute.ago)

    assert_enqueued_with(job: ChatResponseJob, args: [ chat ]) { ChatResumeJob.perform_now }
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

  private
    def chat_asked(at)
      chat = @user.chats.create!(title: "Question")
      chat.messages.create!(role: "user", content: "Hi", created_at: at)
      chat
    end
end
