class AssetTransferLinksController < ApplicationController
  before_action :require_preview_features!
  before_action :set_entry

  def new
    return unless require_account_permission!(@entry.account)

    @link = AssetTransferLink.writable_for_entry(@entry, user: Current.user).first
    @candidates = AssetTransferLink.candidates_for(@entry, user: Current.user).includes(:account, :entryable) unless @link
  end

  def create
    return unless require_account_permission!(@entry.account)

    counterpart = AssetTransferLink.candidates_for(@entry, user: Current.user).find(params.require(:candidate_id))
    outgoing, incoming = @entry.trade.qty.negative? ? [ @entry, counterpart ] : [ counterpart, @entry ]
    AssetTransferLink.confirm!(outgoing_entry: outgoing, incoming_entry: incoming, user: Current.user)
    redirect_to account_path(@entry.account), notice: t("asset_transfer_links.create.success")
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, ActiveRecord::RecordNotFound
    redirect_to account_path(@entry.account), alert: t("asset_transfer_links.create.failed")
  end

  def destroy
    return unless require_account_permission!(@entry.account)

    link = AssetTransferLink.writable_for_entry(@entry, user: Current.user).first!
    link.destroy!
    redirect_to account_path(@entry.account), notice: t("asset_transfer_links.destroy.success")
  end

  private
    def set_entry
      @entry = Current.accessible_entries.where(entryable_type: "Trade").find(params[:trade_id])
    end
end
