class Assistant::Function::UpdateRetirementPlanStream < Assistant::Function
  include Assistant::Function::RetirementPlanSupport
  include Assistant::Function::RetirementPlanStreamSupport

  class << self
    def name
      "update_retirement_plan_stream"
    end

    def description
      <<~INSTRUCTIONS
        Changes a spending, income or one-off line in the user's retirement
        plan, by its id from get_retirement_plan. Only the fields passed
        change.

        Setting the amount of the Living costs line (source
        seeded_living_costs) makes the FI number use that amount instead of
        the last 12 months' spending: use it when the user expects to spend
        a different amount in retirement. A changed amount is in today's
        money.

        Paraphrase the change back to the user and get their agreement first.
        Returns the line and the updated plan, as get_retirement_plan does.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[stream_id],
      properties: {
        stream_id: { type: "string", description: "The line's id from get_retirement_plan." },
        **stream_properties,
        clear: {
          type: "array", items: { type: "string", enum: CLEARABLE },
          description: "Years to empty: start_year (from now) or end_year (to the end of the plan)."
        }
      }
    )
  end

  def call(params = {})
    stream = find_stream(params["stream_id"])
    return unknown_stream if stream.nil?

    attributes, problem = stream_attributes(params.except("stream_id"))
    return problem if problem
    return error("nothing_to_change", "Pass at least one field to change.") if attributes.empty?

    return error("validation_failed", stream.errors.full_messages.to_sentence) unless stream.update(attributes)

    reload_retirement_plan
    { success: true, stream: stream_payload(stream), retirement_plan: retirement_plan_payload }
  end
end
