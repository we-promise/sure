# A conversation with the assistant, on RubyLLM's persisted chat: its messages, tool calls and
# run claim are RubyLLM's (acts_as_chat), and Ai::Conversation answers it in ChatResponseJob.
# The route picks the model each turn, so a chat that was never answered has none.
class Chat < ApplicationRecord
  # The most accounts and categories the prompt lists by name.
  ACCOUNTS_ROSTER_LIMIT = 25
  CATEGORY_NAMES_LIMIT = 60

  belongs_to :user
  has_one :family, through: :user
  has_one :viewer, class_name: "User", foreign_key: :last_viewed_chat_id, dependent: :nullify # "Last chat user has viewed"

  acts_as_chat owner: :family

  # Who answers the turn now running (Ai::Conversation); each reply it writes keeps a copy.
  attr_accessor :served_by

  # When the last message the running turn answers was asked: as the turn started, or as a queued
  # message joined it. One saved later belongs to a newer turn (#fail_reply!).
  attr_accessor :asked_at

  validates :title, presence: true

  scope :ordered, -> { order(created_at: :desc) }

  class << self
    def start!(prompt)
      transaction { create!(title: generate_title(prompt)).tap { _1.ask_assistant_later(prompt) } }
    end

    def generate_title(prompt)
      prompt.first(80)
    end

    # Deletes the chats nobody has written in since `time`, with their messages, tool calls and
    # RubyLLM usage rows; `llm_usages`, the cost history Sure shows, stays. A chat a live turn holds
    # or a queued message waits in is kept; a claim whose lease ran out (a stopped turn's worker
    # died) holds nothing. Each is checked again under the lock a new message takes; one its owner
    # deleted after the batch was read is skipped. Returns how many went.
    def delete_unused_since(time)
      unused_since(time).find_each.count do |chat|
        chat.with_lock do
          next false unless unused_since(time).exists?(chat.id)

          chat.ruby_llm_usages.delete_all(:delete_all) # the association would nullify them
          chat.destroy!
        end
      rescue ActiveRecord::RecordNotFound
        false
      end
    end

    private
      def unused_since(time)
        where(claim_token: nil).or(where(claimed_until: ..Time.current)).where(created_at: ...time)
          .where.not(Message.where("messages.chat_id = chats.id").where(created_at: time..).arel.exists)
          .where.not(RubyLLM::ActiveRecord::QueuedMessage.where(chat_type: name).where("ruby_llm_queued_messages.chat_id = chats.id").arel.exists)
      end
  end

  # Saves the person's message, dropping the last failure's, and asks for a reply in a job.
  # While a turn runs, the message is queued instead and the running turn takes it at its next
  # step; if that turn ends first, the job answers it. Messages still queued from a turn that
  # failed keep their place: a new one queues behind them. Returns the message or the queued message.
  # The row lock holds off a worker's claim until the message is saved, and a worker re-reads the
  # history when it claims, so a message saved as a turn starts is never left out of it.
  def ask_assistant_later(content)
    message = with_lock do
      if running?
        update!(reply_error: nil) if reply_error?
        Ai::RubyLlmInternals.queue_message(self, content)
      else
        # A Stop that found no turn running would otherwise stop this message's reply.
        update!(reply_error: nil, cancelled: false)
        if ruby_llm_queued_messages.exists?
          Ai::RubyLlmInternals.queue_message(self, content)
        else
          messages.create!(role: "user", content:)
        end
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
  # that ran keep their results, and a reply the turn left unfinished (cut short, broken off or
  # empty) is written again in full. A cancel left over from the deadline would stop it at once.
  # Returns false, doing nothing, when no reply failed or the failed turn's run still holds the
  # chat: clearing its cancel then would let it go on.
  # Checked under the lock a new message takes, whose turn may have started since this record
  # was read.
  def retry!
    retried = with_lock do
      next false if reply_error.blank? || running?

      unfinished_reply&.destroy!
      update!(reply_error: nil, cancelled: false)
    end
    return false unless retried

    broadcast_status
    ChatResponseJob.perform_later(self)
    true
  end

  # Ends a reply that failed or never came, so the chat offers Retry; an empty reply it left goes.
  # Under the lock a new message takes. Once a person's message is saved after `asked_before` (when
  # the failed turn started), the chat has moved on to a newer turn, answered or not, so the
  # failure isn't shown; a run that holds the chat by now is left to answer. Returns whether the
  # reply was failed.
  def fail_reply!(error = I18n.t("chat.errors.default"), asked_before: nil)
    failed = with_lock do
      next false if running? || (asked_before && messages.where(role: "user").where("messages.created_at > ?", asked_before).exists?)

      last = messages.last

      last.destroy! if placeholder?(last)
      update!(reply_error: error)
    end
    broadcast_status
    failed
  end

  # Whether a reply is on its way and nothing streams yet: the last message is the person's, a
  # tool's result, or a round of tool calls; or, with no turn running, messages wait in the queue.
  def awaiting_reply?
    reply_error.blank? && (awaiting_reply_after?(messages.last) || (!running? && ruby_llm_queued_messages.exists?))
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

  # The system prompt for a turn on `route`. A new household gets the intro (app/prompts/chat_intro);
  # anyone else the family's override or the route's folder (app/prompts/chat_system), with the
  # session context after it, so an override keeps the date and currency: chat_system's, when the
  # route's folder has none.
  def instructions_for(route)
    locale = user.locale.presence || user.family.locale.presence
    locals = prompt_locals(route)
    if user.ui_layout_intro?
      Ai::Prompt.for(:chat_intro, default: "chat_intro", route: nil, family: user.family, locale:, locals:).instructions
    else
      prompt = Ai::Prompt.for(:chat, default: "chat_system", route:, family: user.family, locale:, locals:)
      context = prompt.context
      context ||= Ai::Prompt.for(:chat, default: "chat_system", route: nil, family: nil, locale:, locals:).context if user.family.ai_prompt(:chat_system)
      "#{prompt.instructions}\n#{context}"
    end
  end

  # What the prompt is filled with. The accounts and categories are in a fixed order, so each
  # turn's prompt has the same bytes as the last (a server's prompt cache keys on them), and
  # collapse to counts for a large family or a small context window (the route's model's, as the
  # transport budgets it), so the prompt's tail stays cheap.
  def prompt_locals(route = nil)
    family = user.family
    accounts = user.accessible_accounts.visible.order(:created_at, :id).to_a
    categories = family.categories.order(:created_at, :id).pluck(:name)
    small = route&.model&.context_window.to_i.between?(1, Assistant::TokenBudget::SMALL_CONTEXT_THRESHOLD - 1)
    {
      today: Date.current, date_format: family.date_format, currency: Money::Currency.new(family.currency),
      accounts:, list_accounts: !small && accounts.size <= ACCOUNTS_ROSTER_LIMIT,
      account_counts: accounts.group_by(&:accountable_type).map { |type, group| "#{group.size} #{type}" }.join(", "),
      categories:, list_categories: !small && categories.size <= CATEGORY_NAMES_LIMIT
    }
  end

  # The id its tools' AI requests carry (Ai::CallContext.job).
  def correlation_id = "chat:#{id}"

  def messages_target = ActionView::RecordIdentifier.dom_id(self, :messages)
  # A Stop or the deadline has ended the turn, which still holds the chat until RubyLLM reaches its
  # next checkpoint: the model's next chunk, or the read timeout. Its message shows once it lets go.
  def stopping? = reply_error.present? && running?

  def status_target = ActionView::RecordIdentifier.dom_id(self, :status)

  # The person's language: their replies, errors and status are written in it.
  def locale = user.locale.presence || user.family.locale

  # In the person's language whatever thread it runs on (a job, the deadline's timer).
  def broadcast_status
    I18n.with_locale(locale) do
      broadcast_replace_to self, target: status_target, partial: "chats/status", locals: { chat: self }
    end
  end

  private
    def awaiting_reply_after?(last)
      return false if last.nil?

      last.role.in?(%w[user tool]) || (last.role == "assistant" && tool_round?(last))
    end

    # The reply a worker was writing when it died.
    def placeholder?(last) = blank_reply?(last) && !tool_round?(last)

    def blank_reply?(message) = message&.role == "assistant" && message.content.blank?

    def tool_round?(message) = message.ruby_llm_tool_calls.load.any?

    # The assistant messages from just after the answer before the first of `answers` to the last
    # of them: the rounds whose calls those answers carry, and no more of a long chat. A reply with
    # text and tool calls is an answer whose calls go to the next one, so the range starts after
    # a reply without calls.
    def replies_leading_to(answers)
      first, last = answers.minmax_by { [ _1.created_at, _1.id ] }
      replies = messages.where(role: "assistant").where("(messages.created_at, messages.id) <= (?, ?)", last.created_at, last.id)
      before = replies.where.not(content: [ nil, "" ]).where.not(id: RubyLLM::ActiveRecord::ToolCall.select(:message_id))
        .where("(messages.created_at, messages.id) < (?, ?)", first.created_at, first.id).reorder(:created_at, :id).last
      before ? replies.where("(messages.created_at, messages.id) > (?, ?)", before.created_at, before.id) : replies
    end

    # The last reply when it didn't finish: empty, or cut short (`cancelled`). RubyLLM saves a
    # reply's text only once it's whole, so `error` comes only from replies the external assistant
    # client wrote before it moved onto RubyLLM's chat.
    def unfinished_reply
      last = messages.last
      last if last&.role == "assistant" && !tool_round?(last) && (last.content.blank? || last.finish_reason.to_s.in?(%w[cancelled error]))
    end
end
