# Turns down a suggested refund (Family::AutoRefundMatchable):
# /transactions/:transaction_id/refund_suggestion. Accepting one is linking it
# (RefundsController#create). Like unlinking, it isn't behind
# Preview features, so a suggestion stays answerable after the preview is
# turned off.
class RefundSuggestionsController < ApplicationController
  before_action :set_suggestion

  # "Not a refund": the pair is never suggested again as one. It may be a
  # transfer instead, which the suggestion kept from being offered.
  def destroy
    purchase_date = @suggestion.purchase_entry.date
    @suggestion.reject!
    Current.family.auto_match_transfers!(on_or_after: purchase_date)
    redirect_back_or_to transactions_path, notice: t(".success")
  rescue ActiveRecord::RecordNotFound
    suggestion_gone
  end

  private
    def set_suggestion
      entry = Current.accessible_entries.find(params[:transaction_id])
      raise ActiveRecord::RecordNotFound unless entry.transaction?

      # A suggestion for a purchase the user can't see answers as if there were none.
      visible = Current.accessible_entries.where(entryable_type: "Transaction").select(:entryable_id)
      @suggestion = Refund.pending.where(outflow_transaction_id: visible).find_by(inflow_transaction_id: entry.entryable_id)
      return suggestion_gone unless @suggestion && (params[:refund_id].blank? || params[:refund_id] == @suggestion.id)

      return unless require_account_permission!(entry.account, redirect_path: transactions_path)
      require_account_permission!(@suggestion.purchase_entry.account, redirect_path: transactions_path)
    end

    # Confirmed or removed by another request (a double click, a sync) meanwhile.
    def suggestion_gone
      redirect_back_or_to transactions_path, alert: t("refund_suggestions.gone")
    end
end
