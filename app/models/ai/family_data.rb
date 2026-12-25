# What households lose when instance endpoints or models are deleted: their keys and own models on
# those endpoints, and their route entries for those models. The database cascades the deletion;
# this counts it first, turns off family routes left empty, and records what went. Such a route never
# goes back to the instance route: the household chose its models, and the instance's may send its
# data somewhere else.
module Ai::FamilyData
  Counts = Data.define(:families, :keys, :models, :entries, :routes_off) do
    def none? = to_h.values.all?(&:zero?)
  end

  module_function

  def counts(endpoints: AiEndpoint.none, models: AiModel.none)
    credentials = AiEndpointCredential.where(ai_endpoint: endpoints)
    family_models = AiFamilyModel.where(ai_endpoint_credential: credentials)
    entries = AiFamilyRouteEntry.where(ai_model: AiModel.where(ai_endpoint: endpoints).or(AiModel.where(id: models)))
                                .or(AiFamilyRouteEntry.where(ai_family_model: family_models))
    families = credentials.distinct.pluck(:family_id) | entries.joins(:ai_family_route).distinct.pluck("ai_family_routes.family_id")
    kept = AiFamilyRouteEntry.where.not(id: entries).select(:ai_family_route_id)
    routes_off = AiFamilyRoute.where(off: false, follows_chat: false, id: entries.where.not(ai_family_route_id: kept).select(:ai_family_route_id)).count
    Counts.new(families: families.size, keys: credentials.count, models: family_models.count, entries: entries.count, routes_off:)
  end

  # Runs the deletion in a transaction, which may be a caller's, then turns emptied routes off and
  # records what went. `source` names who deleted.
  def removing(endpoints: AiEndpoint.none, models: AiModel.none, source:)
    lost = counts(endpoints:, models:)
    names = endpoints.pluck(:name) + models.includes(:ai_endpoint).map { "#{_1.ai_endpoint.name}/#{_1.name}" }
    ApplicationRecord.transaction do
      yield
      AiFamilyRoute.turn_off_empty!
      record(lost, names, source) unless lost.none?
    end
    lost
  end

  # The entry rolls back with the deletion; the log line waits until it commits.
  def record(lost, names, source)
    message = "AI endpoints or models deleted with household data: #{names.join(", ")}"
    DebugLogEntry.capture(category: "ai", level: "warn", message:, source:, metadata: lost.to_h.merge(deleted: names))
    ActiveRecord.after_all_transactions_commit do
      Rails.logger.warn("[Ai::FamilyData] #{message} (#{lost.to_h.map { "#{_1}=#{_2}" }.join(" ")})")
    end
  end
end
