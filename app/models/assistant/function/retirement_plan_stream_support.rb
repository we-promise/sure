# The fields the stream tools share with the web's stream form. Currency is
# not among them: a line is entered in the family's currency, as on the web,
# and a seeded loan line keeps its loan's.
module Assistant::Function::RetirementPlanStreamSupport
  CLEARABLE = %w[start_year end_year].freeze

  private
    def stream_properties
      {
        kind: {
          type: "string", enum: RetirementPlan::Stream::KINDS,
          description: "expense: yearly spending the portfolio pays once retired. income: a pension or similar, set against that spending once retired. one_off: a single amount out of the portfolio in start_year."
        },
        name: { type: "string", description: "Short label, e.g. 'State Pension', 'New car'." },
        annual_amount: {
          type: "number",
          description: "Amount a year in the family's currency and today's money (for one_off, the whole amount). Greater than zero."
        },
        start_year: { type: "integer", description: "First calendar year it applies. Leave out for from now. Work it out from the user's birth year when they give an age." },
        end_year: { type: "integer", description: "Last calendar year it applies. Leave out for to the end of the plan. Ignored for one_off." },
        indexed: { type: "boolean", description: "Rises with inflation. True for most spending and for inflation-linked pensions; false for fixed amounts such as a loan repayment." }
      }
    end

    # Attributes from whichever of the fields were passed. An error result
    # instead when one cannot be what the user meant.
    def stream_attributes(params)
      attributes = {}

      if params.key?("kind")
        return [ nil, error("invalid_kind", "kind must be one of #{RetirementPlan::Stream::KINDS.join(', ')}.") ] unless RetirementPlan::Stream::KINDS.include?(params["kind"])
        attributes[:kind] = params["kind"]
      end

      attributes[:name] = params["name"].to_s.strip if params.key?("name")

      if params.key?("annual_amount")
        amount = BigDecimal(params["annual_amount"].to_s, exception: false)
        return [ nil, error("invalid_annual_amount", "annual_amount must be a number greater than zero.") ] unless amount&.positive?
        attributes[:annual_amount] = amount
      end

      %w[start_year end_year].each do |key|
        next unless params.key?(key)
        year = whole_number(params[key])
        return [ nil, error("invalid_#{key}", "#{key} must be a whole year, e.g. 2045.") ] if year.nil?
        attributes[key.to_sym] = year
      end

      if params.key?("indexed")
        indexed = params["indexed"]
        return [ nil, error("invalid_indexed", "indexed must be true or false.") ] unless [ true, false ].include?(indexed)
        attributes[:indexed] = indexed
      end

      clear = Array(params["clear"]).map(&:to_s)
      return [ nil, error("invalid_clear", "clear accepts only #{CLEARABLE.join(', ')}.") ] if (clear - CLEARABLE).any?
      clear.each do |key|
        return [ nil, error("conflicting_clear", "#{key} is both set and cleared.") ] if attributes.key?(key.to_sym)
        attributes[key.to_sym] = nil
      end

      [ attributes, nil ]
    end

    def find_stream(id)
      return nil unless valid_uuid?(id.to_s)
      return nil if retirement_plan.new_record?

      retirement_plan.streams.find_by(id: id)
    end

    def unknown_stream
      error("unknown_stream", "No line with this id in the user's retirement plan. Call get_retirement_plan for the current ids.")
    end
end
