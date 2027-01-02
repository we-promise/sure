class CashFlowsController < ApplicationController
  before_action :require_preview_features!

  def show
    response.headers["Cache-Control"] = "private, no-store"
    start_date, end_date = parse_date(params[:start_date]), parse_date(params[:end_date])
    unless start_date && end_date && start_date <= end_date
      return render json: { error: "invalid_period" }, status: :unprocessable_entity
    end

    group_by = params[:group_by].presence || "category"
    unless IncomeStatement::CashFlowGraph::GROUPINGS.key?(group_by)
      return render json: { error: "invalid_group_by" }, status: :unprocessable_entity
    end

    statement = IncomeStatement.new(Current.family, user: Current.user)
    account_ids = DashboardFilter.new(Current.user, "cashflow_sankey_accounts").shown_ids(statement.eligible_accounts.ids)
    statement = Current.family.income_statement(accounts: Account.where(id: account_ids)) if account_ids
    period = Period.custom(start_date: start_date, end_date: end_date)
    # Resolve reporting dates after ordinary session authentication has set Current.
    Time.use_zone(resolved_timezone) do
      render json: IncomeStatement::CashFlowGraph.new(statement, period: period, group_by: group_by)
    end
  end

  private
    def parse_date(value)
      return unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      date = Date.iso8601(value)
      date if date.year.positive?
    rescue Date::Error
      nil
    end
end
