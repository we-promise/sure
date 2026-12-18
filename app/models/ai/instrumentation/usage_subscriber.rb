# One llm_usages row per HTTP request, retries and failures included, from RubyLLM's
# `usage.ruby_llm`: the family is the usage owner and the call is the workflow Ai::CallContext
# opened. That event carries no error, so a failed row takes it from the `request.ruby_llm` event
# that finishes next, or else from the call's `.ai` event, which finishes last.
#
# Requests outside a call context with a family (health probes, eval runs) write nothing, even
# on a persisted chat, whose own family RubyLLM reports as the owner.
class Ai::Instrumentation::UsageSubscriber
  STATUSES = { succeeded: "succeeded", failed: "failed", cancelled: "cancelled" }.freeze

  def call(event)
    case event.name
    when "usage.ruby_llm" then record_request(event.payload)
    when "request.ruby_llm" then record_request_error(event.payload)
    when Ai::Instrumentation::REJECTED_ANSWER then mark_unusable(event.payload[:call_id])
    else record_call_end(event.payload)
    end
  rescue StandardError => error
    Rails.logger.error("[Ai::Instrumentation::UsageSubscriber] #{error.class}: #{error.message}")
  end

  private
    # The owner and the call's identity, as RubyLLM carried them into the event: both live in
    # fiber storage, which Jev's pool threads inherit, so the payload is complete even from a
    # fan-out thread.
    def owner_and_call(payload)
      [ payload[:owner], (payload[:workflow_metadata] || {}).to_h.stringify_keys ]
    end

    def record_request(payload)
      family, call = owner_and_call(payload)
      return unless family.is_a?(Family) && call["call_id"].present? && call["family_id"] == family.id.to_s

      status = STATUSES.fetch(payload[:status], nil)
      return if status.nil?   # :pending entries finish later as another event

      tokens = Ai::Tokens.from_ruby_llm(payload[:tokens], payload[:cost])
      model = call["model"].presence || payload[:model].to_s

      family.llm_usages.create!(
        provider: call["endpoint"],
        model:,
        operation: call["feature"],
        family_key: call["family_key"] == "true",
        status:,
        call_id: call["call_id"],
        prompt_tokens: tokens.prompt_tokens.to_i,
        completion_tokens: tokens.output_tokens.to_i,
        total_tokens: tokens.total_tokens.to_i,
        cache_read_tokens: tokens.cache_read_tokens,
        cache_creation_tokens: tokens.cache_write_tokens,
        # The provider's own amount, else RubyLLM's from its registry's prices with each
        # AiModel's in their place (Ai::Config#apply_prices); nil when no price is known.
        estimated_cost: price_cleared?(call["endpoint"], model) ? reported_cost(payload[:tokens]) : tokens.cost,
        metadata: {
          route: { endpoint: call["endpoint"], model: },
          correlation_id: call["correlation_id"],
          shadow: (true if call["shadow"] == "true"),
          tokens_unknown: (true unless tokens.known?),
          failed_over_from: call["failed_over_from"],
          escalated_from: call["escalated_from"]
        }.compact
      )
    end

    # A price calculated in this process may be one an admin has cleared; a provider's own isn't.
    def reported_cost(tokens) = Ai::Tokens.valid_cost(tokens.try(:reported_cost))

    def price_cleared?(endpoint_name, model)
      Ai::PriceOverrides.unknown?(Ai::Config.current.endpoint(endpoint_name)&.ruby_llm_provider, model)
    end

    # The request that just failed is the call's newest failed row without an error.
    def record_request_error(payload)
      _family, call = owner_and_call(payload)
      call_id = call["call_id"]
      return if payload[:ai_error].blank? || call_id.blank?

      LlmUsage.where(id: unexplained_failures(call_id).order(created_at: :desc).limit(1).select(:id))
              .update_all([ "metadata = metadata || ?::jsonb", payload[:ai_error].to_json ])
    end

    def unexplained_failures(call_id) = LlmUsage.where(call_id:, status: "failed").where("NOT (metadata ? 'error')")

    # The `.ai` event ends a call. `usage.ruby_llm` rows come from the HTTP requests,
    # so only the event knows how the answering attempt stopped; the error attach follows.
    def record_call_end(payload)
      attach_finish_reason(payload)
      record_error(payload)
      mark_unusable(payload[:call_id]) if payload[:error] == Ai::Error::InvalidOutput.name
    end

    # An answer that can't be used was still billed, so its row stays succeeded: the error's class
    # alone says what became of it.
    def mark_unusable(call_id)
      return if call_id.blank?

      newest_succeeded(call_id).update_all([ "metadata = metadata || ?::jsonb", { error_class: Ai::Error::InvalidOutput.name }.to_json ])
    end

    def newest_succeeded(call_id) = LlmUsage.where(call_id:, status: "succeeded").order(created_at: :desc, id: :desc).limit(1)

    # The answering request of the call: its newest succeeded row. A call whose
    # every request failed has none, which is what the nil says.
    def attach_finish_reason(payload)
      call_id = payload[:call_id]
      return if call_id.blank? || payload[:finish_reason].blank?

      newest_succeeded(call_id).update_all(finish_reason: payload[:finish_reason])
    end

    def record_error(payload)
      return if payload[:error].blank? || payload[:call_id].blank? || payload[:family_id].blank?

      details = { error: payload[:error_message].presence || payload[:error], error_class: payload[:error],
                  http_status_code: payload[:http_status] }.compact
      unexplained_failures(payload[:call_id]).update_all([ "metadata = metadata || ?::jsonb", details.to_json ])
    end
end
