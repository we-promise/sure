class Assistant::Function::UpdateRetirementPlan < Assistant::Function
  include Assistant::Function::RetirementPlanSupport

  PERCENT_PARAMS = %w[
    expected_annual_return_percent inflation_rate_percent safe_withdrawal_rate_percent
    savings_rate_percent return_volatility_percent success_target_percent
  ].freeze
  CLEARABLE = %w[birth_year retirement_date savings_rate].freeze

  class << self
    def name
      "update_retirement_plan"
    end

    def description
      <<~INSTRUCTIONS
        Changes the settings of the user's retirement plan, and which accounts
        fund it. Only the fields passed change. The first save creates the plan
        and adds its starting lines: Living costs from the last 12 months'
        spending, and a repayment line for each loan until it is paid off.

        Call get_retirement_plan first, and before calling this paraphrase the
        change back to the user and get their agreement.

        - mode: "traditional" retires on retirement_date; "fire" finds the
          earliest year the money lasts to end_age.
        - Rates are percentages: 5 means 5%. expected_annual_return is before
          inflation and tax.
        - savings_rate_percent is the share of income saved until retirement.
          To go back to working it out from income and spending, pass
          "savings_rate" in `clear`.
        - funding_account_names replaces the accounts the plan draws on. Use
          names exactly as get_retirement_plan lists them under
          funding.accounts. An empty list goes back to every cash,
          investment and crypto account.

        Returns the updated plan, as get_retirement_plan does. A refused value
        returns success false with the reason; nothing is saved then.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      properties: {
        mode: { type: "string", enum: RetirementPlan::MODES, description: "traditional: retire on retirement_date. fire: retire as early as the money allows." },
        birth_year: { type: "integer", description: "The user's year of birth." },
        retirement_date: { type: "string", description: "ISO 8601 date (YYYY-MM-DD) the user plans to retire on." },
        end_age: { type: "integer", description: "The age the plan runs to, 50 to 120. Default 90." },
        expected_annual_return_percent: { type: "number", description: "Yearly compound return before inflation and tax, in percent. Default 5." },
        inflation_rate_percent: { type: "number", description: "Yearly inflation, in percent. Default 3." },
        safe_withdrawal_rate_percent: { type: "number", description: "Share of the portfolio lived on each year, in percent; sets the FI number. Default 4." },
        savings_rate_percent: { type: "number", description: "Share of income saved until retirement, in percent. Leave out to keep the current one." },
        return_volatility_percent: { type: "number", description: "How far a year's return typically strays from the expected one, in percent, for the Monte Carlo check. Default 12." },
        success_target_percent: { type: "number", description: "Chance of success the FIRE mode's confident year must reach, in percent. Default 90." },
        funding_account_names: {
          type: "array", items: { type: "string" },
          description: "Replaces the accounts that fund the plan. Empty list: every cash, investment and crypto account."
        },
        clear: {
          type: "array", items: { type: "string", enum: CLEARABLE },
          description: "Settings to empty: birth_year, retirement_date, or savings_rate (goes back to the derived rate)."
        }
      }
    )
  end

  def call(params = {})
    attributes, problem = settings_from(params)
    return problem if problem

    funding_ids = nil
    if params.key?("funding_account_names")
      funding_ids, problem = funding_account_ids_for(params["funding_account_names"])
      return problem if problem
    end

    return error("nothing_to_change", "Pass at least one setting, funding_account_names or clear.") if attributes.empty? && funding_ids.nil?

    first_save = retirement_plan.new_record?
    saved = save(attributes, funding_ids)
    return error("validation_failed", retirement_plan.errors.full_messages.to_sentence) unless saved

    # Fresh, as the plan memoizes its figures.
    reload_retirement_plan
    seeded = first_save ? retirement_plan.streams.map { |stream| stream_payload(stream) } : []
    {
      success: true,
      message: first_save ? "Created the retirement plan." : "Updated the retirement plan.",
      seeded_streams: (seeded if seeded.any?),
      retirement_plan: retirement_plan_payload
    }.compact
  end

  private
    def save(attributes, funding_ids)
      retirement_plan.save_settings(attributes, funding_account_ids: funding_ids)
    rescue ActiveRecord::RecordNotUnique
      raise unless retirement_plan.new_record?

      reload_retirement_plan
      retry
    end

    # The settings as the web form sends them: percent fields through the
    # model's *_percent writers, which refuse a non-number rather than read
    # it as zero.
    def settings_from(params)
      attributes = {}

      if params.key?("mode")
        return [ nil, error("invalid_mode", "mode must be one of #{RetirementPlan::MODES.join(', ')}.") ] unless RetirementPlan::MODES.include?(params["mode"])
        attributes[:mode] = params["mode"]
      end

      %w[birth_year end_age].each do |key|
        next unless params.key?(key)
        value = whole_number(params[key])
        return [ nil, error("invalid_#{key}", "#{key} must be a whole number.") ] if value.nil?
        attributes[key.to_sym] = value
      end

      if params.key?("retirement_date")
        date = begin
          Date.iso8601(params["retirement_date"].to_s)
        rescue Date::Error
          nil
        end
        return [ nil, error("invalid_retirement_date", "retirement_date must be a date in YYYY-MM-DD form.") ] if date.nil?
        attributes[:retirement_date] = date
      end

      PERCENT_PARAMS.each do |key|
        next unless params.key?(key)
        value = params[key]
        return [ nil, error("invalid_#{key}", "#{key} must be a number.") ] unless value.is_a?(Numeric) || BigDecimal(value.to_s, exception: false)
        attributes[key.to_sym] = value.to_s
      end

      clear = Array(params["clear"]).map(&:to_s)
      unknown = clear - CLEARABLE
      return [ nil, error("invalid_clear", "clear accepts only #{CLEARABLE.join(', ')}.") ] if unknown.any?

      clear.each do |key|
        if attributes.key?(key.to_sym) || attributes.key?(:"#{key}_percent")
          return [ nil, error("conflicting_clear", "#{key} is both set and cleared.") ]
        end
        attributes[key == "savings_rate" ? :savings_rate_percent : key.to_sym] = nil
      end

      [ attributes, nil ]
    end

    # Names, as the assistant knows the accounts. Only the accounts the plan
    # may draw on are offered, so another member's unshared account is never
    # named, even in an error.
    def funding_account_ids_for(raw_names)
      names = Array(raw_names).map { |name| name.to_s.strip }.compact_blank.uniq
      return [ [], nil ] if names.empty?

      eligible = retirement_plan.eligible_funding_accounts.to_a
      by_name = eligible.group_by(&:name)
      available = eligible.map(&:name).uniq.sort

      unknown = names - by_name.keys
      if unknown.any?
        return [ nil, error("unknown_accounts", "Some names are not accounts the plan can draw on.", unknown_names: unknown, available_accounts: available) ]
      end

      ambiguous = names.select { |name| by_name[name].size > 1 }
      if ambiguous.any?
        return [ nil, error("ambiguous_accounts", "More than one account has this name. Ask the user to rename one in Sure so they can be told apart.", ambiguous_names: ambiguous) ]
      end

      [ names.map { |name| by_name[name].first.id }, nil ]
    end
end
