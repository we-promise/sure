# The state of the instance's AI: which features can't run and why, each model's last checks, the
# lanes and workers, and the text to paste into a bug report. Opening it calls no model; "Run
# checks" queues them on the AI workers, whatever the configuration's source.
class Settings::Ai::HealthController < Settings::Ai::BaseController
  instance_wide read_only: %i[show create]

  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_health"), nil ])
    @health = Ai::Health.new
    @diagnostics = Ai::Diagnostics.new(@health).to_s
  end

  def create
    Ai::ProbeJob.perform_later_for_all
    redirect_to settings_ai_health_path, notice: t(".queued")
  end
end
