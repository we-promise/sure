# What the household's AI used and cost between two dates: each feature on each model, and the latest
# calls with their requests. For family admins; it covers the server's keys and the household's own.
class Settings::Ai::UsageController < Settings::Ai::BaseController
  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), settings_ai_features_path ], [ t("settings.ai.usage.show.page_title"), nil ])
    @month_start = Ai::Spend.month_start.to_date
    set_dates

    usages = Current.family.llm_usages.for_date_range(from, to)
    @statistics = usages.statistics
    @breakdown = LlmUsage::Breakdown.rows(usages)
    @cost_by_key = usages.group(:family_key).pluck(:family_key, Arel.sql("SUM(estimated_cost)")).to_h   # nil where unpriced
    @calls = usages.recent_calls(limit: 100)
    @limits_reached = Current.family.ai_limits_reached
  end

  private
    # This month, as the limits count it, unless dates are given.
    def set_dates
      @end_date = parse_date(params[:end_date]) || [ @month_start, Date.current ].max
      @start_date = parse_date(params[:start_date]) || (params[:end_date].present? ? @end_date - 30.days : @month_start)
      @start_date = @end_date - 30.days if @start_date > @end_date
    end

    # The first day of any month starts when the limits' month does, so a month adds up to them.
    def from = @start_date.day == 1 ? @start_date.in_time_zone("UTC") : @start_date.beginning_of_day

    # Whole months end when the limits' do too.
    def to = (@start_date.day == 1 && @end_date == @end_date.end_of_month ? @end_date.in_time_zone("UTC") : @end_date).end_of_day

    def parse_date(value)
      Date.iso8601(value)
    rescue ArgumentError, TypeError
      nil
    end
end
