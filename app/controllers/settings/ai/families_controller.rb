# Each household's spend on the operator's keys this month, what it went on, and the operator's limit
# for it. A household's own keys, models, routes and spend on its own keys are its business, never
# shown here.
class Settings::Ai::FamiliesController < Settings::Ai::BaseController
  before_action :require_super_admin

  def index
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_families"), nil ])
    @families = Family.order(:name).select(:id, :name, :ai_operator_cost_cap)
    @spend = Ai::Spend.by_family
    @breakdown = Ai::Spend.breakdown_by_family
    @endpoints_at_limit = Ai::Spend.endpoints_at_limit
  end

  def update
    family = Family.find(params[:id])
    raw = params.dig(:family, :ai_operator_cost_cap)
    cap = cost_cap(raw)
    return redirect_to(settings_ai_families_path, alert: t(".invalid")) if raw.present? && cap.nil?

    family.update!(ai_operator_cost_cap: cap)
    redirect_to settings_ai_families_path, notice: t(".saved", family: family.name)
  end
end
