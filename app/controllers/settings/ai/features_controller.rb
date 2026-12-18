# The household's AI features. For now the assistant type: in the app, an external agent (offered
# only when the instance's chat route lists an agent endpoint), or MCP only.
class Settings::Ai::FeaturesController < Settings::Ai::BaseController
  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), nil ])
    @agent_available = agent_available?
  end

  def update
    type = params.require(:family).permit(:assistant_type)[:assistant_type].to_s
    type = "builtin" if type == "external" && !agent_available?
    if Family::ASSISTANT_TYPES.include?(type)
      Current.family.update!(assistant_type: type)
      redirect_to settings_ai_features_path, notice: t(".saved")
    else
      redirect_to settings_ai_features_path, alert: t(".invalid")
    end
  end

  private
    def agent_available? = ai_config.routes_for(:chat).any?(&:agent?)
end
