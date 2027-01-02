class Assistant::Function::GetRetirementPlan < Assistant::Function
  include Assistant::Function::RetirementPlanSupport

  class << self
    def name
      "get_retirement_plan"
    end

    def description
      <<~INSTRUCTIONS
        Returns the user's retirement plan (financial independence / FIRE
        planner): its settings, the FI number and progress towards it, the
        year-by-year outlook on expected returns, the spending and income
        lines it runs on, the accounts that fund it, and a setup checklist.

        Use it when the user asks about retirement, financial independence,
        FIRE, their FI number, or when they could retire, and before changing
        the plan with the other retirement plan tools.

        To guide the user through setting up or reviewing the plan, work
        through `setup.steps` in order, starting at `setup.next_step`:
        - `missing`: the planner has no answer without it. Ask for it.
        - `to_confirm`: a default, or a figure worked out from the user's own
          data, is in use. Explain it in a sentence and ask whether it is
          right; keep it if the user is happy.
        - `set`: the user already chose it. Skip it unless they want to
          revisit it.
        Ask one or two questions at a time, in plain words, with the step's
        `detail` as context. Use the user's answers to call
        update_retirement_plan (settings and funding accounts) or
        create_retirement_plan_stream / update_retirement_plan_stream
        (living costs, pensions and other income, one-off costs). Paraphrase
        what you are about to save and get the user's agreement first. After
        saving, summarise `outlook` and `figures` from the response.

        Figures are estimates before tax, on the plan's own assumptions;
        present them that way, not as advice.

        Set include_monte_carlo to also run the plan on thousands of random
        return paths and get its chance of success. It is slower, so only ask
        for it when the user wants that check or the plan looks complete.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      properties: {
        include_monte_carlo: {
          type: "boolean",
          description: "Also run the Monte Carlo check (chance the money lasts). Default false."
        }
      }
    )
  end

  def call(params = {})
    retirement_plan_payload(include_monte_carlo: ActiveModel::Type::Boolean.new.cast(params["include_monte_carlo"]) == true)
  end
end
