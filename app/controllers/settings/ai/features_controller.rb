# What AI does for this household: each feature with its settings. Chat can be answered in Sure, by
# an agent this server lists, or not at all (a household that uses only its own agent, through MCP).
class Settings::Ai::FeaturesController < Settings::Ai::BaseController
  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), nil ])
    @agents = agents
    @calibrated = Current.family.ai_routes_for(:categorize).any? { _1.model.capable?(:calibrated_confidence) }
    load_household_models
    load_keys if helpers.household_choices_shown?
  end

  def update
    updates = assistant_updates.merge(categorization_updates)
    return redirect_to(settings_ai_features_path(anchor: "categorize"), alert: t(".invalid")) if updates.value?(:invalid)

    Current.family.update!(updates)
    redirect_to settings_ai_features_path(anchor: updates.key?(:assistant_type) ? "chat" : "categorize")
  end

  private
    def load_keys
      @key_endpoints = AiEndpoint.cloud.where(agent: false).order(:name).to_a
      @unused_keys = Current.family.ai_endpoint_credentials.includes(:ai_endpoint, ai_family_models: :ai_family_route_entries).reject(&:usable?)
      @needs_own_key = @key_endpoints.select { _1.api_key.blank? && Ai::DownMarks.key_down?(_1.to_config) }.map(&:id)
      @family_spend = Ai::Spend.for_family(Current.family)
      @limits_reached = Current.family.ai_limits_reached
    end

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
