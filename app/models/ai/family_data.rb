# What households lose when instance endpoints or models are deleted: their keys and own models on
# those endpoints, and their route entries for those models. The database cascades the deletion;
# this counts it first, deletes family routes left empty (they go back to the instance route), and
# records what went.
module Ai::FamilyData
  Counts = Data.define(:families, :keys, :models, :entries) do
    def none? = to_h.values.all?(&:zero?)
  end

  module_function

  def counts(endpoints: AiEndpoint.none, models: AiModel.none)
    credentials = AiEndpointCredential.where(ai_endpoint: endpoints)
    family_models = AiFamilyModel.where(ai_endpoint_credential: credentials)
    entries = AiFamilyRouteEntry.where(ai_model: AiModel.where(ai_endpoint: endpoints).or(AiModel.where(id: models)))
                                .or(AiFamilyRouteEntry.where(ai_family_model: family_models))
    families = credentials.distinct.pluck(:family_id) | entries.joins(:ai_family_route).distinct.pluck("ai_family_routes.family_id")
    Counts.new(families: families.size, keys: credentials.count, models: family_models.count, entries: entries.count)
  end

  # Runs the deletion in a transaction, then prunes and logs. `source` names who deleted.
  def removing(endpoints: AiEndpoint.none, models: AiModel.none, source:)
    lost = counts(endpoints:, models:)
    names = endpoints.pluck(:name) + models.includes(:ai_endpoint).map { "#{_1.ai_endpoint.name}/#{_1.name}" }
    ApplicationRecord.transaction do
      yield
      AiFamilyRoute.prune_empty!
    end
    record(lost, names, source) unless lost.none?
    lost
  end

  def record(lost, names, source)
    message = "AI endpoints or models deleted with household data: #{names.join(", ")}"
    Rails.logger.warn("[Ai::FamilyData] #{message} (#{lost.to_h.map { "#{_1}=#{_2}" }.join(" ")})")
    DebugLogEntry.capture(category: "ai", level: "warn", message:, source:, metadata: lost.to_h.merge(deleted: names))
  end
end
