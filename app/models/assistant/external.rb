# The external assistant's (OpenClaw's) settings, from ENV or Setting. Ai::LegacyEnvConfig makes
# them an agent endpoint, which answers chat through Ai::Conversation, and the hostings page
# shows them.
class Assistant::External
  Config = Struct.new(:url, :token, :model, :agent_id, keyword_init: true)

  class << self
    def configured?(inputs = Ai::LegacyEnvConfig::Inputs.live)
      config = config(inputs)
      config.url.present? && config.token.present? && config.model.present?
    end

    def config(inputs = Ai::LegacyEnvConfig::Inputs.live)
      selected = selected_model(inputs)
      legacy = legacy_model(inputs)
      Config.new(
        url: inputs.value("EXTERNAL_ASSISTANT_URL", :external_assistant_url),
        token: inputs.value("EXTERNAL_ASSISTANT_TOKEN", :external_assistant_token),
        model: selected || legacy,
        # The routing header always follows the model that is sent. A legacy
        # EXTERNAL_ASSISTANT_AGENT_ID only applies while no model is selected.
        agent_id: selected ? agent_id_for(selected) : inputs.env("EXTERNAL_ASSISTANT_AGENT_ID") || agent_id_for(legacy)
      )
    end

    private
      # Explicitly selected model (env or Settings), or nil when only legacy config exists.
      def selected_model(inputs) = inputs.value("EXTERNAL_ASSISTANT_MODEL", :external_assistant_model)

      # Pre-discovery installs routed with X-Agent-Id and defaulted to "main"
      # when nothing was set. Keep that default so URL + token installs keep working.
      def legacy_model(inputs)
        legacy = inputs.value("EXTERNAL_ASSISTANT_AGENT_ID", :external_assistant_agent_id) || "main"
        return legacy if legacy.start_with?("openclaw")

        "openclaw/#{legacy}"
      end

      def agent_id_for(model)
        return "main" if model.blank? || model.in?([ "openclaw", "openclaw/default" ])

        model.delete_prefix("openclaw/").presence || "main"
      end
  end
end
