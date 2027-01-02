# The household's own keys on the server's providers, and its limit on them, shown on AI features. A
# saved key is checked on an AI worker (Ai::KeyProbeJob), never from the web.
class Settings::Ai::KeysController < Settings::Ai::BaseController
  # Each key's check as it is now, for a page that may have missed its broadcast
  # (stream_catch_up_controller.js).
  def index
    @credentials = Current.family.ai_endpoint_credentials
    respond_to { |format| format.turbo_stream }
  end

  def update
    @endpoint = AiEndpoint.for_family_keys.find(params[:endpoint_id])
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
    credential = Current.family.ai_endpoint_credentials.find_by!(ai_endpoint_id: params[:endpoint_id])
    ApplicationRecord.transaction do
      credential.destroy!
      AiFamilyRoute.turn_off_empty!
    end
    redirect_to settings_ai_features_path(anchor: "keys"), notice: t(".removed", name: credential.ai_endpoint.name)
  end

  def limit
    saved = Current.family.update(ai_own_cost_cap: params.dig(:family, :ai_own_cost_cap))
    redirect_to settings_ai_features_path(anchor: "keys"), saved ? { notice: t(".saved") } : { alert: t(".invalid") }
  end
end
