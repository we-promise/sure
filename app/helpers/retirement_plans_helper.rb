module RetirementPlansHelper
  # What the FI number is worked out from. While the plan has its living costs
  # line, that is the line by its current name, with the year it has to cover
  # and why that one where it is not the saved retirement date's.
  def living_costs_explainer(plan, as_of:)
    line = plan.living_costs_stream
    return t("retirement_plans.show.living_costs_source.spending") if line.nil?
    return t("retirement_plans.show.living_costs_source.no_rate", name: line.name) if plan.living_costs_without_rate?(as_of: as_of)

    year = plan.living_costs_year(as_of: as_of)
    key = if year.nil? then "without_date"
    elsif plan.retirement_date.nil? then "fire_without_date"
    elsif plan.retirement_date.year < year then "date_passed"
    else "with_date"
    end

    [ t("retirement_plans.show.living_costs_source.line", name: line.name),
      t("retirement_plans.show.living_costs_year.#{key}", year: year) ].join(" ")
  end
end
