# What the household's AI used and cost between two dates: each feature on each model, and the latest
# calls with their requests. For family admins; it covers the server's keys and the household's own.
class Settings::Ai::UsageController < Settings::Ai::BaseController
  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.llm_usage"), nil ])
    @month_start = Ai::Spend.month_start.to_date
    set_dates

    usages = Current.family.llm_usages.for_date_range(@start_date.beginning_of_day, @end_date.end_of_day)
    @statistics = usages.statistics
    @breakdown = LlmUsage::Breakdown.rows(usages)
    @cost_by_key = usages.group(:family_key).pluck(:family_key, Arel.sql("SUM(estimated_cost)")).to_h   # nil where unpriced
    @calls = usages.recent_calls(limit: 100)
    @limits_reached = Current.family.ai_limits_reached
  end

  private
    def set_dates
      @end_date = parse_date(params[:end_date]) || Date.current
      @start_date = parse_date(params[:start_date]) || (@end_date - 30.days)
      @start_date, @end_date = @end_date - 30.days, @end_date if @start_date > @end_date
    end

    def parse_date(value)
      Date.iso8601(value)
    rescue ArgumentError, TypeError
      nil
    end
end
