class Transactions::FiltersController < ApplicationController
  # Renders the transactions search filter menu, lazy-loaded into the filter
  # popover so the index doesn't pay for the account/category/merchant/tag
  # lists on every request while the popover is closed.
  def show
    @q = search_params
    @show_activity_type_filter = helpers.transactions_activity_type_available? || @q[:activity_types].present?
    @transaction_activity_types = transaction_activity_types if @show_activity_type_filter
    render layout: false if turbo_frame_request?
  end

  private
    def transaction_activity_types
      trade_labels = %w[Buy Sell]
      search = Transaction::Search.new(Current.family, filters: @q.slice(:active_accounts_only),
        accessible_account_ids: Current.user.accessible_accounts.select(:id))
      cash_labels = search.transactions_scope.where(investment_activity_label: trade_labels).distinct.pluck(:investment_activity_label)
      Transaction::ACTIVITY_LABELS - (trade_labels - cash_labels - Array(@q[:activity_types]))
    end

    def search_params
      cleaned_params = params.fetch(:q, {})
              .permit(
                :start_date, :end_date, :search, :amount,
                :amount_operator, :active_accounts_only, :budget_id,
                accounts: [], account_ids: [],
                categories: [], merchants: [], types: [], activity_types: [], tags: [], status: [], ai_status: [],
                attachment_status: [], reconcile_status: []
              )
              .to_h
              .compact_blank

      cleaned_params.delete(:amount_operator) unless cleaned_params[:amount].present?

      if cleaned_params[:ai_status]
        cleaned_params[:ai_status] &= Transaction::Search::AI_STATUSES
        cleaned_params.delete(:ai_status) if cleaned_params[:ai_status].empty?
      end

      if cleaned_params[:attachment_status]
        cleaned_params[:attachment_status] &= Transaction::Search::ATTACHMENT_STATUSES
        cleaned_params.delete(:attachment_status) if cleaned_params[:attachment_status].empty?
      end

      cleaned_params
    end
end
