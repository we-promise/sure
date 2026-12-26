# Links money coming in to the purchase it refunds, and unlinks it. Nested
# under the refund's entry: /transactions/:transaction_id/refund.
#
# Linking sits behind Preview features. Unlinking does not, so a link stays
# removable by anyone who can edit it after they turn the preview off. Nor
# does the dialog for a refund with a suggestion, so it can still be answered,
# or for the rest of a refund already linked in part.
class RefundsController < ApplicationController
  before_action :set_entry
  before_action :require_preview_features!, only: %i[new create], unless: -> { helpers.refund_suggestion(@entry) || @entry.rest_of_linked_refund? }

  # The search step, or with purchase_id the confirm step and its preview.
  def new
    return unless require_account_permission!(@entry.account, redirect_path: transactions_path)

    @blocker = @entry.transaction.refund_link_blocker(as: :refund)
    @blocker ||= :already_linked if @entry.transaction.refund?
    return if @blocker

    if params[:purchase_id].present?
      @purchase_entry = linkable_purchase_entries.find(params[:purchase_id])
      # Read before the preview link below, which takes its place on the refund.
      suggestion = helpers.refund_suggestion(@entry)
      @suggestion = suggestion if suggestion&.purchase_entry == @purchase_entry
      @refund_link = Refund.new(inflow_transaction: @entry.transaction, outflow_transaction: @purchase_entry.transaction, status: "confirmed")
      @summary = @refund_link.summary(visible_account_ids: Current.user.accessible_accounts.pluck(:id).to_set) if @refund_link.valid?
      # More than what's left, by itself or at the exchange rate: offer to link just the part that fits.
      too_much = @refund_link.errors.any? && @refund_link.errors.all? { |error| error.type == :exceeds_purchase }
      @fitting_amount = @refund_link.fitting_amount if too_much || @summary&.over_refunded
    else
      @search = Refund::PurchaseSearch.new(refund: @entry.transaction, user: Current.user, query: params[:q])
      # The purchases' refunds, for the "Partly/Fully refunded" label each row shows as the list does.
      @refund_links_by_inflow, @refund_links_by_outflow = Refund.for_page(@search.results.map { |result| result.entry.entryable_id })
    end
  end

  def create
    return unless require_account_permission!(@entry.account, redirect_path: transactions_path)

    purchase_entry = linkable_purchase_entries.find(refund_params[:purchase_entry_id])
    return unless require_account_permission!(purchase_entry.account, redirect_path: transactions_path)

    if refund_params[:fitting_part].present?
      link_fitting_part(purchase_entry)
    else
      Refund.link!(refund: @entry.transaction, purchase: purchase_entry.transaction)
      redirect_back_or_to transactions_path, notice: t(".success")
    end
  rescue ActiveRecord::RecordInvalid => e
    redirect_back_or_to transactions_path, alert: e.record.errors.full_messages.to_sentence
  end

  # With refund_id, unlinks only that link, so an Unlink pressed on a link
  # that was replaced meanwhile doesn't remove its replacement.
  def destroy
    refund_link = @entry.transaction.refund_as_inflow
    raise ActiveRecord::RecordNotFound unless refund_link
    raise ActiveRecord::RecordNotFound if params[:refund_id].present? && params[:refund_id] != refund_link.id

    return unless require_account_permission!(@entry.account, redirect_path: transactions_path)
    return unless require_account_permission!(refund_link.purchase_entry.account, redirect_path: transactions_path)

    # Remembered like "Not a refund", so the pair isn't suggested again.
    refund_link.reject!
    redirect_back_or_to transactions_path, notice: t(".success")
  end

  private
    # Submitted from inside the dialog: after linking the part that fits, the
    # dialog carries on with the rest, so it can be matched to more purchases.
    def link_fitting_part(purchase_entry)
      rest = Refund.link_fitting_part!(refund: @entry.transaction, purchase: purchase_entry.transaction)
      flash[:refund_progress] = t(".fitting_part_continue",
        fit: helpers.format_money(@entry.amount_money.abs - rest.amount_money.abs),
        purchase: purchase_entry.name,
        rest: helpers.format_money(rest.amount_money.abs))
      redirect_to new_transaction_refund_path(rest)
    rescue ActiveRecord::RecordInvalid => e
      flash[:refund_alert] = e.record.errors.full_messages.to_sentence
      redirect_to new_transaction_refund_path(@entry, purchase_id: purchase_entry.id)
    end

    def set_entry
      @entry = Current.accessible_entries.find(params[:transaction_id])
      raise ActiveRecord::RecordNotFound unless @entry.transaction?
    end

    # Outflow transactions in accounts the user can write to.
    def linkable_purchase_entries
      Current.family.entries
        .where(entryable_type: "Transaction", account_id: Current.family.accounts.writable_by(Current.user).select(:id))
        .includes(:account, entryable: :category)
    end

    def refund_params
      params.require(:refund).permit(:purchase_entry_id, :fitting_part)
    end
end
