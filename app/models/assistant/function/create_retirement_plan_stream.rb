class Assistant::Function::CreateRetirementPlanStream < Assistant::Function
  include Assistant::Function::RetirementPlanSupport
  include Assistant::Function::RetirementPlanStreamSupport

  class << self
    def name
      "create_retirement_plan_stream"
    end

    def description
      <<~INSTRUCTIONS
        Adds a spending, income or one-off line to the user's retirement plan:
        a pension, retirement spending that differs from today's, or a big
        future cost such as a car, school fees or a wedding.

        Amounts are yearly, in the family's currency and today's money; the
        planner grows indexed lines with inflation. When the user gives an
        age ("my pension starts at 67"), work out the calendar year from the
        plan's birth year. Do not add a pension pot that is already counted
        as a funding account as income as well.

        Before calling, paraphrase the line back to the user (kind, name,
        amount, years, whether it rises with inflation) and get their
        agreement. If the plan does not exist yet this saves it with default
        settings; call update_retirement_plan for its settings.

        Returns the new line and the updated plan, as get_retirement_plan does.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(required: %w[kind name annual_amount], properties: stream_properties)
  end

  def call(params = {})
    attributes, problem = stream_attributes(params.except("clear"))
    return problem if problem
    return error("missing_fields", "kind, name and annual_amount are required.") unless attributes.values_at(:kind, :name, :annual_amount).all?(&:present?)

    attributes[:indexed] = true unless attributes.key?(:indexed)
    stream = create(attributes)
    return error("validation_failed", stream.errors.full_messages.to_sentence) unless stream.persisted?

    reload_retirement_plan
    { success: true, stream: stream_payload(stream), retirement_plan: retirement_plan_payload }
  end

  private
    # As the web: a first line also saves the plan, in one transaction so an
    # invalid line leaves no empty plan behind, and without seeding, which
    # only a settings save does.
    def create(attributes)
      stream = nil
      RetirementPlan.transaction do
        retirement_plan.save! if retirement_plan.new_record?
        stream = retirement_plan.streams.new(attributes.merge(source: "manual"))
        stream.save || raise(ActiveRecord::Rollback)
      end
      stream
    rescue ActiveRecord::RecordNotUnique
      raise unless retirement_plan.new_record?

      reload_retirement_plan
      retry
    end
end
