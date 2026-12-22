# Runs the AI health checks in a worker, where the AI work they check runs, so the health page never
# calls a model: one job per model, so a slow one holds up no other, and one for the document store.
# Without arguments it queues those. The results go to Ai::SharedState (Ai::Health::Report), then
# open health pages reload.
#
# A failed check is a result, not an error, so the job doesn't retry: "Run checks" does. A model
# checked less than a minute ago is skipped, so a second click doesn't pay for its checks again.
class Ai::ProbeJob < ApplicationJob
  STREAM = "admin_ai_health".freeze

  queue_as Ai::Routes::QUEUES.fetch(:background)
  sidekiq_options retry: false

  def self.perform_later_for_all
    Ai::Health.routed_models.each { perform_later(_1.endpoint.name, _1.name) }
    perform_later(store: true) if Ai::Health::DocumentStore.checkable?
  end

  def perform(endpoint = nil, model = nil, store: false)
    if store
      Ai::Health::DocumentStore.check!
    elsif endpoint
      check_model(Ai::Config.current.model(endpoint, model)) or return
    else
      return self.class.perform_later_for_all
    end

    # A refresh, not new markup: each page reloads its own URL, so its `?locale=` and CSRF token
    # stay its own.
    Turbo::StreamsChannel.broadcast_refresh_to(STREAM)
  end

  private
    # Claimed first, so two jobs for one model (two clicks, two workers) send one check; the claim
    # outlives the slowest probe and goes when it's done.
    def check_model(model)
      return if model.nil? || Ai::Health::Report.for_model(model)&.recent?

      claim = "ai:probe_claim:#{model.endpoint.name}/#{model.name}"
      return if Ai::SharedState.claim(claim, job_id, expires_in: model.endpoint.timeout_seconds * 3 + 60)

      begin
        probe = Ai::Health::Probe.new(model)
        results = probe.call
        mark_down(model, probe) if probe.error
        Ai::Health::Report.store(model, results:, context_window: (Ai::ServerInfo.context_window(model) if results.values.any?(&:passing?)))
      ensure
        Ai::SharedState.delete_if(claim, job_id)
      end
    end

    # A model that can't be reached is skipped by production's calls too. One its server doesn't
    # list isn't, as some gateways don't list every model they serve, nor one answered by another.
    def mark_down(model, probe)
      return if probe.error.is_a?(Ai::Error::OtherModel)
      return if probe.reachability == :models && probe.error.is_a?(Ai::Error::ModelMissing)
      return unless Ai::DownMarks::FAILOVER.any? { probe.error.is_a?(_1) }

      Ai::DownMarks.mark(Ai::Route.new(feature: :probe, model:), probe.error)
    end
end
