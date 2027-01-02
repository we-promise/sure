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
    credential = Current.family.ai_endpoint_credentials.find_or_initialize_by(ai_endpoint: @endpoint)
    credential.assign_attributes(key_params.merge(check_result: "checking"))
    credential.save!
    Ai::KeyProbeJob.perform_later(credential.id)
    redirect_to settings_ai_features_path(anchor: helpers.dom_id(@endpoint, :key)), notice: t(".saved", name: @endpoint.name)
  rescue ActiveRecord::RecordInvalid => e
    credential.restore_attributes(%w[check_result])
    respond_to do |format|
      format.html { redirect_to settings_ai_features_path(anchor: "keys"), alert: error_message(e) }
      # In place, to keep what was typed.
      format.turbo_stream do
        render turbo_stream: turbo_stream.replace(helpers.dom_id(@endpoint, :key), partial: "settings/ai/keys/endpoint",
                                                  locals: { endpoint: @endpoint, credential:, needs_own_key: false }), status: :unprocessable_entity
      end
    end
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

  private
    def key_params
      permitted = params.fetch(:key, {}).permit(:api_key, :extra_headers_json, :remove_extra_headers)
      permitted[:api_key] = permitted[:api_key].to_s.strip
      permitted.delete(:api_key) if permitted[:api_key] == MASKED_KEY
      settle_headers(permitted, :extra_headers)
      permitted
    end
end
