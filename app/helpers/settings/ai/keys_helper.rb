module Settings::Ai::KeysHelper
  # "$0.40 / $1.60 per million tokens", "Free" or "No price".
  def family_model_price(model)
    route = Ai::Route.new(feature: :chat, model: model.to_config)
    input, output = route.price.values_at(:input, :output)
    return t("settings.ai.keys.price.free") unless route.paid?
    return t("settings.ai.keys.price.none") if input.nil? || output.nil?

    t("settings.ai.keys.price.per_million", input: number_to_currency(input, unit: "$", precision: 2),
                                            output: number_to_currency(output, unit: "$", precision: 2))
  end

  def ai_limit_message(limit) = t("settings.ai.keys.limit_reached", **limit.message_values)
end
