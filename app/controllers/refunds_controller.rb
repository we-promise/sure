# Links money coming in to the purchase it refunds, and unlinks it. Nested
# under the refund's entry: /transactions/:transaction_id/refund.
#
# Linking sits behind Preview features. Unlinking does not, so a link stays
# removable by anyone who can edit it after they turn the preview off.
class RefundsController < ApplicationController
  before_action :set_entry
  before_action :require_preview_features!, only: %i[new create]

  # The search step, or with purchase_id the confirm step and its preview.
  def new
    return unless require_account_permission!(@entry.account, redirect_path: transactions_path)

    @blocker = @entry.transaction.refund_link_blocker(as: :refund)
    @blocker ||= :already_linked if @entry.transaction.refund_as_inflow.present?
    return if @blocker

    if params[:purchase_id].present?
      @purchase_entry = linkable_purchase_entries.find(params[:purchase_id])
      @refund_link = Refund.new(inflow_transaction: @entry.transaction, outflow_transaction: @purchase_entry.transaction, status: "confirmed")
      @summary = @refund_link.summary(visible_account_ids: Current.user.accessible_accounts.pluck(:id).to_set) if @refund_link.valid?
    else
      @search = Refund::PurchaseSearch.new(refund: @entry.transaction, user: Current.user, query: params[:q])
    end
  end

  def create
    return unless require_account_permission!(@entry.account, redirect_path: transactions_path)

    purchase_entry = linkable_purchase_entries.find(refund_params[:purchase_entry_id])
    return unless require_account_permission!(purchase_entry.account, redirect_path: transactions_path)

    Refund.link!(refund: @entry.transaction, purchase: purchase_entry.transaction)
    redirect_back_or_to transactions_path, notice: t(".success")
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

    refund_link.destroy!
    redirect_back_or_to transactions_path, notice: t(".success")
  end

  private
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
      params.require(:refund).permit(:purchase_entry_id)
    end
end
