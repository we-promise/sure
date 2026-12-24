# One model's last checks, as Ai::ProbeJob stored them in Ai::SharedState, so the health page shows
# them without calling a model. Kept for a day with their age; the key names the endpoint's URL, key
# and headers by digest (Ai::DownMarks.credential), so a changed endpoint starts unchecked.
class Ai::Health::Report < Data.define(:checked_at, :worker, :results, :context_window)
  KEPT_FOR = 24.hours
  # An older report still shows, marked as old.
  STALE_AFTER = 5.minutes
  # The shortest gap between two checks of one model: a second click doesn't pay for them again.
  MIN_GAP = 60.seconds

  class << self
    # { model => Report or nil }, in one read.
    def for_models(models)
      stored = Ai::SharedState.read_many(models.map { key(_1) })
      models.index_with { |model| stored[key(model)]&.then { from_json(_1) } }
    rescue RedisClient::Error => error
      Rails.logger.warn("[Ai::Health::Report] couldn't read the stored checks: #{error.class}")
      models.index_with(nil)
    end

    def for_model(model) = for_models([ model ])[model]

    def store(model, results:, context_window: nil)
      report = new(checked_at: Time.current, worker: Ai::Health::Worker.identity, results:, context_window:)
      Ai::SharedState.write(key(model), report, expires_in: KEPT_FOR)
      report
    end

    def from_json(json)
      new(checked_at: Time.zone.parse(json["checked_at"]), worker: json["worker"], context_window: json["context_window"],
          results: json["results"].to_h { |name, result| [ name.to_sym, Ai::Health::Result.from_json(result) ] })
    end

    # The settings that decide the checks are part of it, so a change to them is checked at once.
    def key(model)
      checks = Digest::SHA256.hexdigest([ model.endpoint.probe_check, model.capabilities.map(&:to_s).sort ].to_json).first(8)
      "ai/health/model/#{Ai::DownMarks.credential(model.endpoint)}/#{model.name}/#{checks}"
    end
  end

  def stale? = checked_at < STALE_AFTER.ago

  def recent? = checked_at > MIN_GAP.ago

  # The reachability check comes first (Ai::Health::Probe#checks).
  def reachability = results.values.first

  # A check that was answered means the model is up, whatever the server's models list says.
  def up? = results.values.any?(&:answered?)

  def capability(name) = results[name.to_sym]
end
