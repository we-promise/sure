module Settings::Ai::KeysHelper
  # "$0.40 / $1.60 per million tokens", "Free" or "No price", for an operator or household model.
  def ai_model_price(model)
    config = model.is_a?(AiFamilyModel) ? model.to_config : model.to_config(model.ai_endpoint.to_config)
    route = Ai::Route.new(feature: :chat, model: config)
    input, output = route.price.values_at(:input, :output)
    return t("settings.ai.keys.price.free") unless route.paid?
    return t("settings.ai.keys.price.none") if input.nil? || output.nil?

    t("settings.ai.keys.price.per_million", input: number_to_currency(input, unit: "$", precision: 2),
                                            output: number_to_currency(output, unit: "$", precision: 2))
  end

  # Which key a route entry runs on: always the household's for its own model; for an operator
  # model, the household's when it holds one on that endpoint.
  def ai_key_chip(model, keyed_endpoints)
    ours = model.is_a?(AiFamilyModel) || keyed_endpoints.include?(model.ai_endpoint_id)
    render DS::Pill.new(label: t("settings.ai.keys.chip.#{ours ? "ours" : "server"}"), tone: ours ? :info : :neutral, marker: false)
  end

  def ai_limit_message(limit)
    t("settings.ai.keys.limit_reached", **limit.message_values)
  end
end
