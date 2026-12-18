# What AI does for this household: each feature with its settings. Chat can be answered in Sure, by
# an agent this server lists, or not at all (a household that uses only its own agent, through MCP).
class Settings::Ai::FeaturesController < Settings::Ai::BaseController
  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), nil ])
    @agents = agents
    @calibrated = Current.family.ai_routes_for(:categorize).any? { _1.model.capable?(:calibrated_confidence) }
  end

  def update
    updates = assistant_updates.merge(categorization_updates)
    return redirect_to(settings_ai_features_path(anchor: "categorize"), alert: t(".invalid")) if updates.value?(:invalid)

    Current.family.update!(updates)
    redirect_to settings_ai_features_path(anchor: updates.key?(:assistant_type) ? "chat" : "categorize")
  end

  private
    def agents = ai_config.routes_for(:chat).select(&:agent?).map { _1.endpoint.name }.uniq

    def assistant_updates
      permitted = params.require(:family).permit(:chat, :agent_chat)
      return {} if permitted.empty?
      return { assistant_type: permitted[:chat] == "1" ? "builtin" : "mcp_only" } if permitted.key?(:chat)

      { assistant_type: permitted[:agent_chat] == "1" && agents.any? ? "external" : "builtin" }
    end

    # Behind the preview gate, as they have been.
    def categorization_updates
      return {} unless preview_features_enabled?

      params.require(:family).permit(:categorization_confidence_threshold, :categorization_shadow_rate).to_h.symbolize_keys
            .compact_blank.transform_values { unit_interval(_1) }
    end

    def unit_interval(raw)
      value = Float(raw.to_s.strip)
      value.between?(0, 1) ? value : :invalid
    rescue ArgumentError
      :invalid
    end
end
