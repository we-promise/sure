# Chat through an external agent (OpenClaw) for families whose chat mode is external: the chat's
# recent messages go to the agent and its streamed answer becomes the assistant's message.
class Assistant::External
  Config = Struct.new(:url, :token, :model, :agent_id, :session_key, keyword_init: true)
  MAX_CONVERSATION_MESSAGES = 20

  class << self
    def for_chat(chat)
      new(chat)
    end

    def configured?
      config.url.present? && config.token.present? && config.model.present?
    end

    def available_for?(user)
      configured? && allowed_user?(user)
    end

    def allowed_user?(user)
      allowed = ENV["EXTERNAL_ASSISTANT_ALLOWED_EMAILS"]
      return true if allowed.blank?
      return false if user&.email.blank?

      allowed.split(",").map { |e| e.strip.downcase }.include?(user.email.downcase)
    end

    def config
      Config.new(
        url: ENV["EXTERNAL_ASSISTANT_URL"].presence || Setting.external_assistant_url.presence,
        token: ENV["EXTERNAL_ASSISTANT_TOKEN"].presence || Setting.external_assistant_token.presence,
        model: selected_model || legacy_model,
        agent_id: routing_agent_id,
        session_key: ENV.fetch("EXTERNAL_ASSISTANT_SESSION_KEY", "agent:main:main")
      )
    end

    private
      # Explicitly selected model (env or Settings), or nil when only legacy config exists.
      def selected_model
        ENV["EXTERNAL_ASSISTANT_MODEL"].presence || Setting.external_assistant_model.presence
      end

      # Pre-discovery installs routed with X-Agent-Id and defaulted to "main"
      # when nothing was set. Keep that default so URL + token installs keep working.
      def legacy_model
        legacy = ENV["EXTERNAL_ASSISTANT_AGENT_ID"].presence || Setting.external_assistant_agent_id.presence || "main"
        return legacy if legacy.start_with?("openclaw")

        "openclaw/#{legacy}"
      end

      # The routing header always follows the model that is sent. A legacy
      # EXTERNAL_ASSISTANT_AGENT_ID only applies while no model is selected.
      def routing_agent_id
        model = selected_model
        return ENV["EXTERNAL_ASSISTANT_AGENT_ID"].presence || agent_id_for(legacy_model) if model.blank?

        agent_id_for(model)
      end

      def agent_id_for(model)
        return "main" if model.blank? || model.in?([ "openclaw", "openclaw/default" ])

        model.delete_prefix("openclaw/").presence || "main"
      end
  end

  attr_reader :chat

  def initialize(chat)
    @chat = chat
  end

  # Answers the chat's last message; a failure becomes the chat's `reply_error`.
  def respond
    raise Assistant::Error, I18n.t("chat.errors.unavailable") unless self.class.configured? && self.class.allowed_user?(chat.user)

    messages = conversation_messages
    reply = nil
    # Created with the first text, so a worker that dies before it leaves the message unanswered,
    # for ChatResumeJob.
    model = Ai::Sequencer.external_chat(chat.user) do
      build_client.chat(messages:, user: "sure-family-#{chat.user.family_id}") do |text|
        reply ||= chat.messages.create!(role: "assistant", content: "", ai_model: "external-agent")
        reply.update!(content: reply.content + text)
      end
    end
    raise Assistant::Error, I18n.t("chat.errors.no_answer", reason: "empty") if reply.nil? || reply.content.blank?

    reply.update!(ai_model: model) if model.present?
  rescue => error
    Rails.logger.error("[Assistant::External] #{error.class}: #{error.message}") unless error.is_a?(Assistant::Error)
    # Text that came before the failure stays to read; Retry writes the reply again.
    reply.content.blank? ? reply.destroy! : reply.update!(finish_reason: "error") if reply&.persisted?
    chat.update!(reply_error: error.is_a?(Assistant::Error) ? error.message : I18n.t("chat.errors.default"))
    nil
  end

  private
    def build_client
      Assistant::External::Client.new(
        url: self.class.config.url,
        token: self.class.config.token,
        model: self.class.config.model,
        agent_id: self.class.config.agent_id,
        session_key: self.class.config.session_key
      )
    end

    def conversation_messages
      chat.messages.visible.last(MAX_CONVERSATION_MESSAGES).map { { role: _1.role, content: _1.content } }
    end
end
