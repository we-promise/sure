# Links a purchase to the transaction that paid for it by hand, or undoes the link.
class PurchaseLinksController < ApplicationController
  PICKER_LIMIT = 50
  PICKER_DAYS = 90

  before_action :require_preview_features!
  before_action :set_purchase
  before_action :ensure_can_change

  def new
    @query = params[:q].to_s.strip
    @candidates = candidates
    @entries = @query.present? ? search : []
    render layout: turbo_frame_request? ? false : "application"
  end

  def create
    entry = Current.annotatable_entries.where(entryable_type: "Transaction").find(params[:entry_id])
    @purchase.link!(entry, manual: true)
    redirect_to purchase_path(@purchase), notice: t(".linked")
  rescue Purchase::LinkError
    redirect_to purchase_path(@purchase), alert: t(".not_linkable")
  end

  # Unlinking reopens the purchase for matching, so a purchase with nothing linked stays as it
  # is. It also changes the linked transaction, so the user must still be able to annotate the
  # one linked when the purchase is locked. Someone else's purchase is out of sight once
  # unlinked, so its viewer goes back to the list.
  def destroy
    outcome = @purchase.with_lock do
      entry = @purchase.linked_transaction&.entry
      next :not_linked unless entry
      next :not_authorized unless Current.annotatable_entries.exists?(entry.id)

      @purchase.unlink!
      :unlinked
    end

    case outcome
    when :not_linked then redirect_to purchase_path(@purchase), alert: t(".not_linked")
    when :not_authorized then redirect_to purchase_path(@purchase), alert: t("purchases.not_authorized")
    else
      visible = Purchase.visible_to(Current.user).exists?(@purchase.id)
      redirect_to visible ? purchase_path(@purchase) : purchases_path, notice: t(".unlinked")
    end
  end

  private
    def set_purchase
      @purchase = Purchase.visible_to(Current.user).where(family: Current.family).find(params[:purchase_id])
    end

    def ensure_can_change
      redirect_to purchase_path(@purchase), alert: t("purchases.not_authorized") unless @purchase.changeable_by?(Current.user)
    end

    # Transactions the user may link, leaving out those another purchase already holds.
    def transaction_entries
      Current.annotatable_entries.where(entryable_type: "Transaction").where(parent_entry_id: nil).includes(:account)
        .where.not(entryable_id: Purchase.where.not(transaction_id: nil).where.not(id: @purchase.id).select(:transaction_id))
    end

    def candidates
      ids = @purchase.match_candidate_entry_ids | Purchase::Matcher.new(@purchase).result.entries.map(&:id)
      transaction_entries.where(id: ids).order(:date)
    end

    def search
      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
      around = @purchase.ordered_on || Date.current
      transaction_entries
        .where("entries.name ILIKE ?", pattern)
        .where(date: (around - PICKER_DAYS)..(around + PICKER_DAYS))
        .order(date: :desc)
        .limit(PICKER_LIMIT)
    end
end
