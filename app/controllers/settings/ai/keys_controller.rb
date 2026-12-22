# The household's own keys on the server's providers, and its limit on them, shown on AI features. A
# saved key is checked on an AI worker (Ai::KeyProbeJob), never from the web.
class Settings::Ai::KeysController < Settings::Ai::BaseController
  before_action :set_endpoint, only: %i[update destroy]

  def update
    key = params.dig(:key, :api_key).to_s.strip
    credential = Current.family.ai_endpoint_credentials.find_or_initialize_by(ai_endpoint: @endpoint)
    credential.api_key = key unless key == MASKED_KEY
    credential.check_result = "checking"
    credential.save!
    Ai::KeyProbeJob.perform_later(credential.id)
    redirect_to settings_ai_features_path(anchor: helpers.dom_id(@endpoint, :key)), notice: t(".saved", name: @endpoint.name)
  rescue ActiveRecord::RecordInvalid => e
    redirect_to settings_ai_features_path(anchor: "keys"), alert: error_message(e)
  end

  # Removes the key and the models that need it, and their places in its lists; a list
  # left empty stops its feature.
  def destroy
    credential = Current.family.ai_endpoint_credentials.find_by!(ai_endpoint: @endpoint)
    ApplicationRecord.transaction do
      credential.destroy!
      AiFamilyRoute.turn_off_empty!
    end
    redirect_to settings_ai_features_path(anchor: "keys"), notice: t(".removed", name: @endpoint.name)
  end

  def limit
    raw = params.dig(:family, :ai_own_cost_cap)
    cap = cost_cap(raw)
    return redirect_to(settings_ai_features_path(anchor: "keys"), alert: t(".invalid")) if raw.present? && cap.nil?

    Current.family.update!(ai_own_cost_cap: cap)
    redirect_to settings_ai_features_path(anchor: "keys"), notice: t(".saved")
  end

  private
    def set_endpoint
      @endpoint = AiEndpoint.cloud.where(agent: false).find(params[:endpoint_id])
    end
end
