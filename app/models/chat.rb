# A conversation with the assistant, on RubyLLM's persisted chat: its messages, tool calls and
# run claim are RubyLLM's (acts_as_chat), and Ai::Conversation answers it in ChatResponseJob.
# The route picks the model each turn, so a chat that was never answered has none.
class Chat < ApplicationRecord
  belongs_to :user
  has_one :family, through: :user
  has_one :viewer, class_name: "User", foreign_key: :last_viewed_chat_id, dependent: :nullify # "Last chat user has viewed"

  acts_as_chat owner: :family

  validates :title, presence: true

  scope :ordered, -> { order(created_at: :desc) }

  class << self
    def start!(prompt)
      create!(title: generate_title(prompt)).tap { _1.ask_assistant_later(prompt) }
    end

    def generate_title(prompt)
      prompt.first(80)
    end
  end

  # Saves the person's message, dropping the last failure's, and asks for a reply in a job.
  # While a turn runs, the message is queued instead and the running turn takes it at its next
  # step; if that turn ends first, the job answers it. Returns the message or the queued message.
  # The row lock holds off a worker's claim until the message is saved, and a worker re-reads the
  # history when it claims, so a message saved as a turn starts is never left out of it.
  # (RubyLLM's ask_later would load the chat on its last endpoint, which only a worker running a
  # turn has configured.)
  def ask_assistant_later(content)
    message = with_lock do
      if running?
        update!(reply_error: nil) if reply_error?
        RubyLLM::ActiveRecord::ChatQueue.new(self).push(content:, attachments: nil, steer: true, sender: nil)
      else
        # A Stop that found no turn running would otherwise stop this message's reply.
        update!(reply_error: nil, cancelled: false)
        messages.create!(role: "user", content:)
      end
    end
    broadcast_status unless message.is_a?(Message)
    ChatResponseJob.perform_later(self)
    message
  end

  # Stops the reply: the text so far stays, a running tool finishes, and the chat says it
  # stopped, with Retry. It says so now, under the lock a new message takes, so a turn that lets
  # go of the chat later never writes over a message sent after it. Messages queued for the turn
  # are taken back first, so it doesn't answer them; returns their texts, oldest first, for the
  # person to send again. The lock lets RubyLLM add a message to the chat (a foreign key's KEY
  # SHARE) while it holds a queued row this waits for, which FOR UPDATE would deadlock.
  def stop!
    withdrawn = with_lock("FOR NO KEY UPDATE") do
      waiting = running? || unanswered?
      texts = queued_messages.select(&:withdraw).map(&:content)
      update!(reply_error: I18n.t("chat.errors.stopped")) if waiting
      cancel
      texts
    end
    broadcast_status
    withdrawn
  end

  # Answers again after a failed or timed-out turn, finishing it rather than starting over: tools
  # that ran keep their results, and an answer the deadline cut short is written again in full. A
  # cancel left over from the deadline would stop it at once. Returns false, doing nothing, when
  # no reply failed.
  def retry!
    return false if reply_error.blank?

    transaction do
      stopped_answer&.destroy!
      update!(reply_error: nil, cancelled: false)
    end
    broadcast_status
    ChatResponseJob.perform_later(self)
    true
  end

  # Ends the wait for a reply that never came, so the chat offers Retry.
  def fail_reply!
    update!(reply_error: I18n.t("chat.errors.default"))
    broadcast_status
  end

  # Whether a reply is on its way and nothing streams yet: the last message is the person's, a
  # tool's result, or a round of tool calls.
  def awaiting_reply?
    reply_error.blank? && awaiting_reply_after?(messages.last)
  end

  # Whether a turn is left to answer: a reply waits, a worker died while writing a reply and left
  # its unfinished placeholder, or a message was queued as the last turn ended.
  def unanswered?
    return false if reply_error.present?

    last = messages.last
    awaiting_reply_after?(last) || placeholder?(last) || ruby_llm_queued_messages.exists?
  end

  # The tool calls made on the way to each of `answers` (assistant messages), by answer id: the
  # calls of the rounds since the answer before it, with their results. What the API shows.
  def tool_calls_by_answer(answers)
    answers = answers.select { _1.role == "assistant" }
    return {} if answers.empty?

    replies = replies_leading_to(answers).pluck(:id, Arel.sql("COALESCE(content, '') <> ''"))
    calls = RubyLLM::ActiveRecord::ToolCall.where(message_id: replies.map(&:first)).order(:created_at, :id).to_a
    ActiveRecord::Associations::Preloader.new(records: calls, associations: :result, scope: Message.displayed).call
    calls = calls.group_by(&:message_id)
    since_answer = []
    replies.each_with_object({}) do |(id, answer), by_answer|
      by_answer[id], since_answer = since_answer, [] if answer
      since_answer.concat(calls.fetch(id, []))
    end.slice(*answers.map(&:id))
  end

  # The id its tools' AI requests carry (Ai::CallContext.job).
  def correlation_id = "chat:#{id}"

  def messages_target = ActionView::RecordIdentifier.dom_id(self, :messages)
  def status_target = ActionView::RecordIdentifier.dom_id(self, :status)

  def broadcast_status
    broadcast_replace_to self, target: status_target, partial: "chats/status", locals: { chat: self }
  end

  private
    def awaiting_reply_after?(last)
      return false if last.nil?

      last.role.in?(%w[user tool]) || (blank_reply?(last) && tool_round?(last))
    end

    # The reply a worker was writing when it died.
    def placeholder?(last) = blank_reply?(last) && !tool_round?(last)

    def blank_reply?(message) = message&.role == "assistant" && message.content.blank?

    def tool_round?(message) = message.ruby_llm_tool_calls.load.any?

    # The assistant messages from just after the answer before the first of `answers` to the last
    # of them: the rounds whose calls those answers carry, and no more of a long chat.
    def replies_leading_to(answers)
      first, last = answers.minmax_by { [ _1.created_at, _1.id ] }
      replies = messages.where(role: "assistant").where("(messages.created_at, messages.id) <= (?, ?)", last.created_at, last.id)
      before = replies.where.not(content: [ nil, "" ]).where("(messages.created_at, messages.id) < (?, ?)", first.created_at, first.id).reorder(:created_at, :id).last
      before ? replies.where("(messages.created_at, messages.id) > (?, ?)", before.created_at, before.id) : replies
    end

    def stopped_answer
      last = messages.last
      last if last&.role == "assistant" && last.finish_reason.to_s == "cancelled" && last.ruby_llm_tool_calls.none?
    end
end
