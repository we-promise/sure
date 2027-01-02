# Server AI: the providers this server uses, the models each feature uses and chat's options.
class Settings::Ai::ServerController < Settings::Ai::BaseController
  instance_wide read_only: %i[show]

  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_server"), nil ])
    @agents, @endpoints = AiEndpoint.includes(:ai_models).order(:name).partition(&:agent?)
    @spend = Ai::Spend.by_endpoint((@agents + @endpoints).map(&:name))
    @health = Ai::Health.new
    load_feature_models
    load_households if helpers.household_limits_shown?
  end

  private
    def load_households
      @families = Family.order(:name).select(:id, :name, :ai_operator_cost_cap)
      @family_spend = Ai::Spend.by_family
      @breakdown = Ai::Spend.breakdown_by_family
    end
end
