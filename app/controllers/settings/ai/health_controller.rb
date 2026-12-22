# The last checks' results for the settings pages that show them, and "Run checks". Reading them calls
# no model: the checks run on the AI workers, whatever the configuration's source.
class Settings::Ai::HealthController < Settings::Ai::BaseController
  instance_wide read_only: %i[show create]

  # Redraws each result on an open page, in the reader's own language, and nothing they're typing.
  # Ai::ProbeJob makes the page load it.
  def show
    @health = Ai::Health.new
    @endpoints = AiEndpoint.order(:name).to_a
    render layout: false
  end

  def create
    if params[:return_to] == "documents"
      Ai::ProbeJob.perform_later_for_documents
    else
      Ai::ProbeJob.perform_later_for_all
    end
    redirect_to return_path || settings_ai_server_path, notice: t(".queued")
  end
end
