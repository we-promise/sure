class Provider::Openai::UsageCost
  def self.calculate(model:, usage:, uri_base:)
    reported_cost = openrouter_cost(usage["cost"], uri_base)
    return reported_cost unless reported_cost.nil?

    prompt_tokens = token_count(usage["prompt_tokens"], usage["input_tokens"])
    completion_tokens = token_count(usage["completion_tokens"], usage["output_tokens"])
    return unless prompt_tokens && completion_tokens

    # A positive total alone doesn't tell us which input or output rate to apply.
    return if prompt_tokens.zero? && completion_tokens.zero? && token_count(usage["total_tokens"])&.positive?

    cache_read_tokens = split_cache_read_tokens(model, usage)
    # An invalid cache split leaves the price unknown, but the aggregate usage is still valid.
    return unless cache_read_tokens && cache_read_tokens <= prompt_tokens

    LlmUsage.calculate_cost(
      model: model,
      prompt_tokens: prompt_tokens - cache_read_tokens,
      completion_tokens: completion_tokens,
      cache_read_tokens: cache_read_tokens
    )
  end

  private_class_method def self.token_count(value, fallback = nil)
    value = fallback if value.nil?
    return 0 if value.nil?

    value = Integer(value, 10, exception: false) if value.is_a?(String)
    value if value.is_a?(Integer) && value >= 0
  end

  # OpenAI-compatible usage counts cached input inside prompt_tokens. Anthropic
  # and Mistral bill it at their own cache-read rate, so split it out for both.
  private_class_method def self.split_cache_read_tokens(model, usage)
    return 0 unless LlmUsage::CACHE_WRITE_MULTIPLIERS.key?(LlmUsage.infer_provider(model))

    details = usage["prompt_tokens_details"]
    details = usage["input_tokens_details"] if details.nil?
    return 0 if details.nil?
    return unless details.is_a?(Hash)

    token_count(details["cached_tokens"])
  end

  private_class_method def self.openrouter_cost(value, uri_base)
    # OpenAI-compatible APIs do not share a currency contract for usage.cost.
    # Only OpenRouter's official API reports the account charge in USD credits.
    uri = URI.parse(uri_base.to_s)
    return unless uri.scheme == "https" && uri.port == 443 &&
      %w[openrouter.ai eu.openrouter.ai us.openrouter.ai].include?(uri.host&.downcase) &&
      %w[/api/v1 /api/v1/].include?(uri.path)
    return unless value.is_a?(Numeric)

    cost = BigDecimal(value.to_s, exception: false)
    cost if cost&.finite? && cost >= 0
  rescue URI::InvalidURIError
    nil
  end
end
