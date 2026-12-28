module RetirementPlansHelper
  # Which year the Living costs line has to cover before the FI number reads
  # it, and why that one where it is not the saved retirement date's.
  def living_costs_year_explainer(plan, as_of:)
    year = plan.living_costs_year(as_of: as_of)
    key = if year.nil? then "without_date"
    elsif plan.retirement_date.nil? then "fire_without_date"
    elsif plan.retirement_date.year < year then "date_passed"
    else "with_date"
    end

    t("retirement_plans.show.living_costs_year.#{key}", year: year)
  end
end
