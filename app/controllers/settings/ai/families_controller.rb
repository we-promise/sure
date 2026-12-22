# The operator's limit on a household's spend on the server's keys, shown on Server AI. A
# household's own keys, models, routes and spend on its own keys are its business, never shown there.
class Settings::Ai::FamiliesController < Settings::Ai::BaseController
  before_action :require_super_admin

  def update
    family = Family.find(params[:id])
    raw = params.dig(:family, :ai_operator_cost_cap)
    cap = cost_cap(raw)
    return redirect_to(settings_ai_server_path(anchor: "households"), alert: t(".invalid")) if raw.present? && cap.nil?

    family.update!(ai_operator_cost_cap: cap)
    redirect_to settings_ai_server_path(anchor: "households"), notice: t(".saved", family: family.name)
  end
end
