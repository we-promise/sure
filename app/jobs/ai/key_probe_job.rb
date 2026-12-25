# Checks a family's key on an AI worker, so the web never calls a model: one request to the
# endpoint with the family's key, on the family's first model there, else the endpoint's first.
# It takes the credential's id, never the key, so no secret reaches Redis. The result is stored on
# the credential and replaces the key's status on the family's open Keys page, unless the key was
# replaced while it ran: that key's own check reports it.
class Ai::KeyProbeJob < ApplicationJob
  queue_as Ai::Routes::QUEUES.fetch(:interactive)
  sidekiq_options retry: false

  def perform(credential_id)
    credential = AiEndpointCredential.find_by(id: credential_id)
    return unless credential&.usable?

    result = check(credential)
    # One statement, so a key saved meanwhile (which moves updated_at) can't take this result.
    checked = AiEndpointCredential.where(id: credential.id, updated_at: credential.updated_at)
                                  .update_all(check_result: result.answered? ? "working" : result.failure_code.to_s, checked_at: Time.current)
    return unless checked == 1

    credential.reload

    Turbo::StreamsChannel.broadcast_replace_to([ credential.family, :ai_keys ], target: ActionView::RecordIdentifier.dom_id(credential, :status),
                                               partial: "settings/ai/keys/status", locals: { credential: })
  end

  private
    def check(credential)
      record = credential.ai_family_models.order(:name).first || credential.ai_endpoint.ai_models.order(:name).first
      return Ai::Health::Result.new(status: :failing, failure_code: :model_not_available) unless record

      model = Ai::Config::Model.new(endpoint: credential.endpoint_config, name: record.name, capabilities: record.capabilities)
      Ai::Health::Probe.new(model).reach
    end
end
