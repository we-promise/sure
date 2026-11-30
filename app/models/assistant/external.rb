class Assistant::External < Assistant::Base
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

  def respond_to(message, assistant_message: nil)
    response_completed = false
    assistant_message ||= AssistantMessage.new(chat: chat, content: "", ai_model: "external-agent")

    unless self.class.configured?
      raise Assistant::Error,
        "External assistant is not configured. Set the URL and token in Settings > Self-Hosting or via environment variables."
    end

    unless self.class.allowed_user?(chat.user)
      raise Assistant::Error, "Your account is not authorized to use the external assistant."
    end

    client = build_client
    messages = build_conversation_messages

    model = nil
    completed = respond_unless_cancelled do
      model = client.chat(
        messages: messages,
        user: "sure-family-#{chat.user.family_id}"
      ) do |text|
        stop_cancelled_response unless assistant_message.append_text!(text)
      end
    end
    return unless completed

    if assistant_message.content.blank?
      raise Assistant::Error, "External assistant returned an empty response."
    end

    response_completed = true
    assistant_message.update!(ai_model: model) if model.present?
    assistant_message.finish_streaming!
  rescue Assistant::Error, ActiveRecord::ActiveRecordError => e
    cleanup_partial_response(assistant_message) unless response_completed
    chat.add_error(e)
  rescue => e
    Rails.logger.error("[Assistant::External] Unexpected error: #{e.class} - #{e.message}")
    cleanup_partial_response(assistant_message) unless response_completed
    chat.add_error(Assistant::Error.new("Something went wrong with the external assistant. Check server logs for details."))
  end

  private

    def cleanup_partial_response(assistant_message)
      assistant_message&.destroy! if assistant_message&.persisted?
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("[Assistant::External] Failed to clean up partial response: #{e.message}")
    end

    def build_client
      Assistant::External::Client.new(
        url: self.class.config.url,
        token: self.class.config.token,
        model: self.class.config.model,
        agent_id: self.class.config.agent_id,
        session_key: self.class.config.session_key
      )
    end

    def build_conversation_messages
      chat.conversation_messages.where(status: "complete").ordered.last(MAX_CONVERSATION_MESSAGES).map do |msg|
        { role: msg.role, content: msg.content }
      end
    end
end
