# The external assistant's (OpenClaw's) settings, from ENV or Setting. Ai::LegacyEnvConfig makes
# them an agent endpoint, which answers chat through Ai::Conversation, and the hostings page
# shows them.
class Assistant::External
  Config = Struct.new(:url, :token, :model, :agent_id, keyword_init: true)

  class << self
    def configured?
      config.url.present? && config.token.present? && config.model.present?
    end

    def config
      Config.new(
        url: ENV["EXTERNAL_ASSISTANT_URL"].presence || Setting.external_assistant_url.presence,
        token: ENV["EXTERNAL_ASSISTANT_TOKEN"].presence || Setting.external_assistant_token.presence,
        model: selected_model || legacy_model,
        agent_id: routing_agent_id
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
end
