# The purchases module: what family members bought, from forwarded order emails and receipts.
class PurchasesController < ApplicationController
  before_action :require_preview_features!
  before_action :set_purchase, except: :index
  before_action :ensure_can_change, only: %i[dismiss reprocess apply_categories]

  def index
    @tab = params[:tab] == "to_match" ? "to_match" : "all"
    @query = params[:q].to_s.strip
    @summary = Purchase::Summary.new(visible_purchases, currency: Current.family.currency).call
    @to_match_count = @summary.to_match_count

    scope = visible_purchases.includes(:receipt_scan, items: :category, linked_transaction: :merchant)
    scope = scope.to_match if @tab == "to_match"
    scope = search(scope) if @query.present?
    @start_date = parse_date(params[:start_date])
    @end_date = parse_date(params[:end_date])
    scope = scope.where(ordered_on: @start_date..) if @start_date
    scope = scope.where(ordered_on: ..@end_date) if @end_date
    @month_totals = Purchase::Summary.month_totals(scope, currency: Current.family.currency)
    @pagy, @purchases = pagy(scope.order(Arel.sql("purchases.ordered_on DESC NULLS LAST"), created_at: :desc), limit: safe_per_page(20))
  end

  def show
    @entry = @purchase.linked_transaction&.entry
    @entry = nil unless @entry && Current.accessible_entries.exists?(@entry.id)
    @changeable = @purchase.changeable_by?(Current.user)
    # Unlinking and applying categories change the transaction, so they need the right to annotate
    # it. A receipt's payment is the transaction it was scanned onto, and its categories its own.
    @payment_changeable = @changeable && @purchase.email? && @entry.present? && Current.annotatable_entries.exists?(@entry.id)
  end

  def dismiss
    if @purchase.dismiss!
      redirect_to purchase_path(@purchase), notice: t(".dismissed")
    else
      redirect_to purchase_path(@purchase), alert: t(".not_open")
    end
  end

  def reprocess
    if @purchase.reprocess!
      redirect_to purchase_path(@purchase), notice: t(".reprocessing")
    else
      redirect_to purchase_path(@purchase)
    end
  end

  def apply_categories
    # A receipt's categories come from its scan.
    return redirect_to purchase_path(@purchase), alert: t(".not_applied") if @purchase.receipt?

    @purchase.apply_categories!(Current.user)
    redirect_to purchase_path(@purchase), notice: t(".applied")
  rescue Purchase::LinkError
    redirect_to purchase_path(@purchase), alert: t(".not_applied")
  end

  def original_email
    raise ActiveRecord::RecordNotFound unless @purchase.original_email_downloadable_by?(Current.user)

    send_data @purchase.original_email.download, filename: "order.eml", type: "message/rfc822", disposition: "attachment"
  end

  private
    def visible_purchases
      Purchase.visible_to(Current.user).where(family: Current.family)
    end

    def set_purchase
      @purchase = visible_purchases.find(params[:id])
    end

    def ensure_can_change
      redirect_to purchase_path(@purchase), alert: t("purchases.not_authorized") unless @purchase.changeable_by?(Current.user)
    end

    def search(scope)
      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
      scope.where(
        "purchases.merchant ILIKE :q OR purchases.order_number ILIKE :q OR EXISTS (" \
        "SELECT 1 FROM purchase_items WHERE purchase_items.purchase_id = purchases.id AND purchase_items.name ILIKE :q)",
        q: pattern
      )
    end

    # A date the form didn't send, such as a list or a hash, is no filter.
    def parse_date(value)
      Date.iso8601(value) if value.is_a?(String) && value.present?
    rescue Date::Error
      nil
    end
end
