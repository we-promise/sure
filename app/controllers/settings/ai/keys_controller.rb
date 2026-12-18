# The household's spending, its own keys on the instance's cloud endpoints, and the models it
# added on them. A saved key is checked on an AI worker (Ai::KeyProbeJob), never from the web.
class Settings::Ai::KeysController < Settings::Ai::BaseController
  before_action :set_endpoint, only: %i[update destroy]

  def index
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_keys"), nil ])
    @endpoints = AiEndpoint.cloud.where(agent: false).order(:name).to_a
    @credentials = Current.family.ai_endpoint_credentials.includes(ai_family_models: :ai_family_route_entries).index_by(&:ai_endpoint_id)
    @spend = Ai::Spend.for_family(Current.family)
    @limits_reached = Current.family.ai_limits_reached
    @needs_own_key = @endpoints.select { _1.api_key.blank? && Ai::DownMarks.key_down?(_1.to_config) }.map(&:id)
  end

  def update
    return head :forbidden unless @endpoint.takes_family_key_from?(Current.user)

    key = params.dig(:key, :api_key).to_s.strip
    credential = Current.family.ai_endpoint_credentials.find_or_initialize_by(ai_endpoint: @endpoint)
    credential.api_key = key unless key == MASKED_KEY
    credential.check_result = "checking"
    credential.save!
    Ai::KeyProbeJob.perform_later(credential.id)
    redirect_to settings_ai_keys_path(anchor: helpers.dom_id(@endpoint, :key)), notice: t(".saved", endpoint: @endpoint.name)
  rescue ActiveRecord::RecordInvalid => e
    redirect_to settings_ai_keys_path, alert: error_message(e)
  end

  # Removes the key and the models that need it, and their route entries; a route left empty goes
  # back to the instance route.
  def destroy
    credential = Current.family.ai_endpoint_credentials.find_by!(ai_endpoint: @endpoint)
    ApplicationRecord.transaction do
      credential.destroy!
      AiFamilyRoute.prune_empty!
    end
    redirect_to settings_ai_keys_path, notice: t(".removed", endpoint: @endpoint.name)
  end

  def limit
    raw = params.dig(:family, :ai_own_cost_cap)
    cap = cost_cap(raw)
    return redirect_to(settings_ai_keys_path, alert: t(".invalid")) if raw.present? && cap.nil?

    Current.family.update!(ai_own_cost_cap: cap)
    redirect_to settings_ai_keys_path, notice: t(".saved")
  end

  private
    def set_endpoint
      @endpoint = AiEndpoint.cloud.where(agent: false).find(params[:endpoint_id])
    end
end
