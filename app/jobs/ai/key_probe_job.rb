# Checks a family's key on an AI worker, so the web never calls a model: one request to the
# endpoint with the family's key, on the family's first model there, else the endpoint's first.
# It takes the credential's id, never the key, so no secret reaches Redis. The result is stored on
# the credential and replaces the key's status on the family's open Keys page.
class Ai::KeyProbeJob < ApplicationJob
  queue_as Ai::Routes::QUEUES.fetch(:interactive)
  sidekiq_options retry: false

  def perform(credential_id)
    credential = AiEndpointCredential.find_by(id: credential_id) or return
    endpoint = credential.endpoint_config
    model = credential.ai_family_models.order(:name).first&.name || credential.ai_endpoint.ai_models.order(:name).first&.name

    result = AiHealth::Probe.new(run: true).llm(provider: endpoint.name, endpoint: endpoint.base_url, access_token: endpoint.api_key,
                                                model:, configured: endpoint)
    credential.update!(check_result: result.passing? ? "working" : result.failure_code.to_s, checked_at: result.checked_at || Time.current)

    Turbo::StreamsChannel.broadcast_replace_to([ credential.family, :ai_keys ], target: ActionView::RecordIdentifier.dom_id(credential, :status),
                                               partial: "settings/ai/keys/status", locals: { credential: })
  end
end
