# A household route form submits the feature's whole list as tokens, in order
# (FamilyRoutesController#update): "model:<id>" for an operator model, "own:<id>" for its own.
module Settings::Ai::FamilyRoutesHelper
  def family_route_token(model) = "#{model.is_a?(AiFamilyModel) ? "own" : "model"}:#{model.id}"

  def family_route_tokens(models) = models.map { family_route_token(_1) }

  # The list with entry `index` moved `by` places (-1 up, 1 down); unchanged past either end.
  def family_route_moved(models, index, by) = family_route_tokens(Settings::Ai::RoutesHelper.moved(models, index, by))

  def family_route_without(models, index) = family_route_tokens(models.reject.with_index { |_, i| i == index })

  # Models that can do `feature` and aren't listed yet: the household's own first.
  def family_route_candidates(feature, listed, models:, own_models:)
    (own_models + models).select { |model| !listed.include?(model) && model.serves?(feature) }
  end

  def family_route_endpoint(model) = model.is_a?(AiFamilyModel) ? model.ai_endpoint_credential.ai_endpoint : model.ai_endpoint

  def family_route_model_label(model) = "#{family_route_endpoint(model).name} / #{model.name}"
end
