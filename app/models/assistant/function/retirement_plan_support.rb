# Shared by the retirement plan tools: the signed-in user's own plan, the
# payload that describes it, and the setup steps an assistant walks the user
# through. Always the caller's own plan, as on the web: a plan is per user and
# no tool takes a plan id.
module Assistant::Function::RetirementPlanSupport
  # Column defaults, so a step can tell a setting the user chose from one
  # nobody has looked at yet.
  DEFAULT_ASSUMPTIONS = {
    expected_annual_return: BigDecimal("0.05"),
    inflation_rate: BigDecimal("0.03"),
    safe_withdrawal_rate: BigDecimal("0.04"),
    end_age: 90
  }.freeze

  private
    def retirement_plan
      @retirement_plan ||= RetirementPlan.for(user)
    end

    def reload_retirement_plan
      @retirement_plan = RetirementPlan.for(user)
    end

    # The whole picture, as the planner page shows it on `as_of`. Monte Carlo
    # runs only on request: thousands of paths per call, cached as the page
    # caches it.
    def retirement_plan_payload(as_of: Date.current, include_monte_carlo: false)
      plan = retirement_plan
      projection = plan.projection(as_of: as_of)
      outlook = outlook_for(plan, as_of)

      payload = {
        saved: plan.persisted?,
        url: retirement_plan_url,
        as_of: as_of.iso8601,
        currency: family.currency,
        amounts_note: "Amounts are yearly, in #{family.currency} and before tax. Stream amounts are in the money of the date they were entered (valued_on) and rise with inflation when indexed.",
        settings: settings_payload(plan, as_of),
        figures: figures_payload(plan, projection, as_of),
        outlook: outlook,
        funding: funding_payload(plan),
        streams: plan.streams.order(:kind, :start_year, :name).map { |stream| stream_payload(stream) },
        setup: setup_payload(plan, projection, outlook, as_of)
      }

      left_out = {
        accounts: plan.unconverted_account_count(as_of: as_of),
        streams: plan.unconverted_stream_count(as_of: as_of)
      }.select { |_, count| count.positive? }
      if left_out.any?
        payload[:left_out_for_missing_exchange_rate] = left_out.merge(
          note: "These have no exchange rate to #{family.currency} for today, so the figures leave them out. Tell the user the figures are incomplete."
        )
      end

      payload[:monte_carlo] = monte_carlo_payload(plan, as_of) if include_monte_carlo
      payload
    end

    def settings_payload(plan, as_of)
      {
        mode: plan.mode,
        mode_meaning: plan.mode == "fire" ? "Retire as early as the money allows: the plan finds the earliest year the money lasts to the end age." : "Retire on the retirement date.",
        birth_year: plan.birth_year,
        age_this_year: plan.birth_year && as_of.year - plan.birth_year,
        retirement_date: plan.retirement_date&.iso8601,
        end_age: plan.end_age,
        expected_annual_return_percent: percent(plan.expected_annual_return),
        inflation_rate_percent: percent(plan.inflation_rate),
        safe_withdrawal_rate_percent: percent(plan.safe_withdrawal_rate),
        savings_rate_percent: percent(plan.savings_rate),
        savings_rate_source: plan.savings_rate.nil? ? "derived from income and spending over the last 12 whole months" : "set by the user",
        return_volatility_percent: percent(plan.return_volatility),
        success_target_percent: percent(plan.success_target)
      }
    end

    def figures_payload(plan, projection, as_of)
      reads_line = plan.living_costs_from_line?(as_of: as_of)

      figures = {
        annual_living_costs: amount(projection.annual_living_costs),
        annual_living_costs_source: reads_line ? "the Living costs line the user set" : "median monthly spending over the last 12 whole months, without loan payments, the interest they pay, or money invested",
        fi_number: amount(projection.fi_number),
        current_assets: amount(projection.current_assets),
        progress_percent: percent(projection.progress),
        financially_independent: projection.financially_independent?,
        annual_income: amount(projection.annual_income),
        annual_expenses: amount(projection.annual_expenses),
        effective_savings_rate_percent: percent(projection.effective_savings_rate),
        annual_contribution: amount(projection.annual_contribution)
      }

      notes = []
      notes << "No spending in the last 12 whole months, so there is no FI number yet." if projection.fi_number.nil?
      notes << "No income is tracked in the last 12 whole months, so the plan adds nothing from income whatever the savings rate." if projection.no_tracked_income?
      notes << "Tracked spending is at or above tracked income, so the derived savings rate is 0%. Setting a savings rate plans with one." if projection.spending_uses_all_income?
      figures[:notes] = notes if notes.any?
      figures
    end

    # What the planner answers on expected returns, or why it has no answer.
    def outlook_for(plan, as_of)
      if plan.mode == "fire"
        solution = plan.solve(as_of: as_of)
        return { available: false, reason: unplannable_reason(plan, as_of) } if solution.nil?

        if solution.retirement_year.nil?
          return {
            available: true, lasts_to_end_age: false, retirement_year: nil,
            depletion_age: solution.depletion_age,
            summary: "On expected returns no retirement year lasts to age #{plan.end_age}#{solution.depletion_age ? "; retiring in the last year with spending, the money runs out at #{solution.depletion_age}" : ""}."
          }
        end

        simulation_outlook(plan.simulation(as_of: as_of, retirement_year: solution.retirement_year), plan,
                           summary_prefix: "On expected returns the earliest retirement that lasts to age #{plan.end_age} is")
      else
        simulation = plan.simulation(as_of: as_of)
        return { available: false, reason: unplannable_reason(plan, as_of) } if simulation.nil?

        simulation_outlook(simulation, plan, summary_prefix: "Retiring on the retirement date is")
      end
    end

    def simulation_outlook(simulation, plan, summary_prefix:)
      year = simulation.retirement_year
      before = simulation.rows.find { |row| row.year == year - 1 }
      at_retirement = simulation.value_at_retirement || before&.end_value_real || simulation.current_assets
      last = simulation.rows.last

      {
        available: true,
        retirement_year: year,
        retirement_age: year - plan.birth_year,
        lasts_to_end_age: simulation.survives?,
        depletion_age: simulation.depletion_age,
        portfolio_at_retirement_todays_money: amount(at_retirement),
        portfolio_at_end_age_todays_money: amount(last&.end_value_real),
        summary: "#{summary_prefix} #{year}, at #{year - plan.birth_year}. " +
                 (simulation.survives? ? "The money lasts to age #{plan.end_age}." : "The money runs out at #{simulation.depletion_age}.")
      }
    end

    # Which input the planner is waiting on, in the order the page asks.
    def unplannable_reason(plan, as_of)
      return "needs a birth year" if plan.birth_year.nil?
      return "the end age is already past" unless plan.years_to_plan?(as_of: as_of)
      return "needs a retirement date, or the FIRE mode" if plan.mode != "fire" && plan.retirement_date.nil?

      year = plan.mode == "fire" ? as_of.year : plan.planned_retirement_year(as_of: as_of)
      return "the retirement date is after the end age" if year > plan.birth_year + plan.end_age
      if plan.unconverted_retirement_spending?(as_of: as_of, retirement_year: year) && !plan.retirement_spending?(as_of: as_of, retirement_year: year)
        return "its spending lines wait on an exchange rate"
      end

      "needs spending in retirement: add a Spending line (the first save of the settings adds Living costs from the last 12 months)"
    end

    def funding_payload(plan)
      linked_ids = plan.funding_links.pluck(:account_id).to_set
      eligible = plan.eligible_funding_accounts.order(:name).to_a
      using_default = eligible.none? { |account| linked_ids.include?(account.id) }

      {
        using_default_set: using_default,
        note: using_default ? "No accounts are picked, so the plan draws on every cash, investment and crypto account the user counts in their finances." : "The plan draws only on the accounts marked funds_plan.",
        accounts: eligible.map do |account|
          {
            name: account.name,
            type: account.accountable_type,
            subtype: account.subtype,
            currency: account.currency,
            funds_plan: using_default || linked_ids.include?(account.id)
          }
        end
      }
    end

    def stream_payload(stream)
      {
        id: stream.id,
        kind: stream.kind,
        name: stream.name,
        annual_amount: stream.annual_amount.to_f,
        currency: stream.currency,
        start_year: stream.start_year,
        end_year: stream.end_year,
        indexed: stream.indexed,
        valued_on: stream.valued_on&.iso8601,
        source: stream.source,
        amount_set_by_user: stream.amount_set_by_user
      }
    end

    # The steps a guided setup works through, in order. `missing`: the
    # planner has no answer without it. `to_confirm`: a default or a figure
    # worked out from the user's data is in use; ask once, and keep it if the
    # user is happy. `set`: the user chose it.
    def setup_payload(plan, projection, outlook, as_of)
      streams = plan.streams.to_a
      living = plan.living_costs_stream
      manual = streams.select { |stream| stream.source == "manual" }

      steps = [
        step(:birth_year, plan.birth_year ? :set : :missing,
             "What year were you born?",
             "Every age in the plan counts from it."),
        step(:mode, plan.persisted? ? :set : :to_confirm,
             "Do you want to retire on a date you choose, or as early as the money allows?",
             "traditional retires on the retirement date; fire finds the earliest year the money lasts to the end age."),
        step(:retirement_date, retirement_date_status(plan),
             "When would you like to retire?",
             plan.mode == "fire" ? "Optional in FIRE mode: with a date the plan also shows the Coast FI milestone." : "The plan saves until this date and draws on the portfolio from it."),
        step(:funding_accounts, plan.funding_links.exists? ? :set : :to_confirm,
             "Which accounts should fund your retirement?",
             "Today every cash, investment and crypto account counts. Leave out money that is not for retirement, such as a current account or an emergency fund."),
        step(:living_costs, living_costs_status(plan, living, streams),
             "How much a year do you expect to spend in retirement, in today's money?",
             living ? "The Living costs line is #{money(living.annual_amount, living.currency)} a year, from the last 12 months' spending. Setting its amount makes the FI number use it." : "Saving the settings for the first time adds a Living costs line from the last 12 months' spending (#{money(projection.annual_living_costs, family.currency)} a year)."),
        step(:retirement_income, streams.any? { |stream| stream.kind == "income" } ? :set : :to_confirm,
             "Will you have any income in retirement, such as a state or workplace pension, an annuity or rent? From what age, and how much a year in today's money?",
             "Add each as an income line. A pension pot already counted as a funding account is not also an income line."),
        step(:other_spending, manual.any? { |stream| stream.kind != "income" } ? :set : :to_confirm,
             "Any big costs or changes ahead, such as a new car, a wedding, school fees, helping children, or spending that stops at some age?",
             "One-off amounts and spending lines with start and end years. Loan repayments are added for each loan and end when the loan is paid off."),
        step(:savings_rate, plan.savings_rate.nil? ? :to_confirm : :set,
             "Until you retire, how much of your income do you expect to save?",
             "Now #{percent(projection.effective_savings_rate)}% of #{money(projection.annual_income, family.currency)} a year, worked out from the last 12 whole months."),
        step(:assumptions, assumptions_status(plan),
             "Are you happy with the assumptions: #{percent(plan.expected_annual_return)}% return, #{percent(plan.inflation_rate)}% inflation, a #{percent(plan.safe_withdrawal_rate)}% withdrawal rate, and planning to age #{plan.end_age}?",
             "The return is before inflation and tax.")
      ]

      next_step = steps.find { |s| s[:status] == "missing" } || steps.find { |s| s[:status] == "to_confirm" }

      {
        complete: steps.none? { |s| s[:status] == "missing" },
        next_step: next_step&.dig(:key),
        outlook_available: outlook[:available],
        steps: steps
      }
    end

    def step(key, status, question, detail)
      { key: key.to_s, status: status.to_s, question: question, detail: detail }
    end

    def retirement_date_status(plan)
      return :set if plan.retirement_date
      plan.mode == "fire" ? :to_confirm : :missing
    end

    def living_costs_status(plan, living, streams)
      return :set if living&.amount_set_by_user
      return :to_confirm if living
      streams.any? { |stream| stream.kind == "expense" } ? :set : :missing
    end

    def assumptions_status(plan)
      defaults = DEFAULT_ASSUMPTIONS.all? { |attribute, value| plan.public_send(attribute) == value }
      defaults ? :to_confirm : :set
    end

    def monte_carlo_payload(plan, as_of)
      result = plan.persisted? ? RetirementPlan::MonteCarloCache.fetch(plan, as_of: as_of) : nil
      return { available: false, reason: "needs a saved plan with a retirement to test" } if result.nil?

      {
        available: true,
        paths: RetirementPlan::MONTE_CARLO_PATHS,
        retirement_year: result[:retirement_year],
        success_rate_percent: percent(result[:success_rate]),
        worst_sequence_success_rate_percent: percent(result[:stress_success_rate]),
        success_target_percent: percent(plan.success_target),
        confident_year: result[:confident_year],
        note: "The share of #{RetirementPlan::MONTE_CARLO_PATHS} simulated return paths, at #{percent(plan.return_volatility)}% volatility, on which the money lasts to age #{plan.end_age}." +
              (plan.mode == "fire" ? " confident_year is the first year that reaches the success target." : "")
      }
    end

    # Rejects what the planner would refuse or misread: a non-number, or a
    # fraction where a whole year or age is needed.
    def whole_number(value)
      return value if value.is_a?(Integer)
      return value.to_i if value.is_a?(Float) && value == value.floor

      Integer(value.to_s.strip, 10, exception: false)
    end

    def retirement_plan_url
      host_opts = Rails.application.config.action_mailer.default_url_options || {}
      helpers = Rails.application.routes.url_helpers
      host_opts[:host].present? ? helpers.retirement_plan_url(host_opts) : helpers.retirement_plan_path
    end

    def percent(fraction)
      fraction && (fraction.to_d * 100).round(2).to_f
    end

    def amount(value)
      value && value.to_d.round(currency_precision).to_f
    end

    def money(value, currency)
      Money.new(value || 0, currency).format
    end

    def currency_precision
      @currency_precision ||= Money::Currency.new(family.currency).default_precision
    end

    def error(key, message, extras = {})
      { success: false, error: key, message: message }.merge(extras)
    end
end
