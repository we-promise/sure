class Assistant::Function::DeleteRetirementPlanStream < Assistant::Function
  include Assistant::Function::RetirementPlanSupport
  include Assistant::Function::RetirementPlanStreamSupport

  class << self
    def name
      "delete_retirement_plan_stream"
    end

    def description
      <<~INSTRUCTIONS
        Removes a spending, income or one-off line from the user's retirement
        plan, by its id from get_retirement_plan. A line the plan added
        (Living costs, a loan repayment) does not come back once removed;
        without Living costs the FI number follows the last 12 months'
        spending.

        Name the line to the user and get their agreement first. Returns the
        updated plan, as get_retirement_plan does.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[stream_id],
      properties: { stream_id: { type: "string", description: "The line's id from get_retirement_plan." } }
    )
  end

  def call(params = {})
    stream = find_stream(params["stream_id"])
    return unknown_stream if stream.nil?

    stream.destroy!
    reload_retirement_plan

    { success: true, deleted: stream_payload(stream), retirement_plan: retirement_plan_payload }
  end
end
