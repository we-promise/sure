# One message of a chat, by RubyLLM's role: system, user, assistant or tool. An assistant
# message that called tools keeps the calls (`ruby_llm_tool_calls`) and each result is a `tool`
# message, so a reloaded chat replays the same bytes.
#
# RubyLLM's own Turbo broadcasts stay off: they refresh the whole page, and the chat sits in a
# permanent sidebar frame that a refresh never reaches. Each message replaces itself in the
# chat's list instead, and the chat's status line follows every change.
class Message < ApplicationRecord
  acts_as_message broadcasts: false

  VISIBLE_ROLES = %w[user assistant].freeze
  REPLAY_ONLY_COLUMNS = %w[raw_content raw_reasoning thinking_signature continuation].freeze

  scope :shown, -> { where(role: VISIBLE_ROLES) }
  scope :visible, -> { shown.where.not(content: [ nil, "" ]) }
  # What the page and the API read: without what only a replay to the model needs, which can be
  # kilobytes a message (a provider's raw blocks, encrypted reasoning).
  scope :displayed, -> { select(column_names - REPLAY_ONLY_COLUMNS) }

  before_create :record_who_answered, if: -> { role == "assistant" }

  after_create_commit -> { broadcast_append_to chat, target: chat.messages_target }, if: :shown?
  after_update_commit :broadcast_update
  after_destroy_commit -> { broadcast_remove_to chat }, if: :shown?, unless: :destroyed_by_association
  after_commit -> { chat.broadcast_status }, unless: :destroyed_by_association

  # messages/_user or messages/_assistant.
  def to_partial_path = "messages/#{role}"

  # Has a place on the page (`shown`): an assistant message shows while it streams, and as the
  # tools it used. `visible` messages are the ones with words: what the API and the agent read.
  def shown? = role.in?(VISIBLE_ROLES)

  def tool_names = ruby_llm_tool_calls.map(&:name)

  # A tool result as the function returned it: JSON parsed back, anything else as written.
  def tool_result
    JSON.parse(content.to_s)
  rescue JSON::ParserError
    content
  end

  private
    def record_who_answered
      self.ai_model ||= chat.model&.model_id
      assign_attributes(chat.served_by) if chat.served_by
    end

    # RubyLLM writes each message into an assistant placeholder, so a tool result arrives as an
    # update that takes its "Thinking" bubble off the page.
    def broadcast_update
      if shown?
        broadcast_replace_to chat
      elsif role_previously_was.in?(VISIBLE_ROLES)
        broadcast_remove_to chat
      end
    end
end
