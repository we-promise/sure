class SplitsController < ApplicationController
  before_action :set_entry
  before_action :require_split_write_permission!, only: %i[create update destroy]

  def new
    set_form_options
    set_refunds
  end

  def create
    unless @entry.transaction.splittable_by_hand?
      redirect_back_or_to transactions_path, alert: t("splits.create.not_splittable")
      return
    end

    # A rule run, an API request or a double submit can split it between the check above and
    # here; split_once! re-checks under a lock. A refunded purchase moves its refunds to the
    # parts the dialog names.
    done = if @entry.transaction.refunds_as_outflow.confirmed.exists?
      @entry.split_refunded_once!(build_splits, refund_parts: refund_parts_param)
    else
      @entry.split_once!(build_splits)
    end

    unless done
      redirect_back_or_to transactions_path, alert: t("splits.create.not_splittable")
      return
    end
    @entry.sync_account_later

    redirect_back_or_to transactions_path, notice: t("splits.create.success")
  rescue ActiveRecord::RecordInvalid => e
    redirect_back_or_to transactions_path, alert: e.message
  end

  def edit
    resolve_to_parent!

    unless @entry.split_parent?
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end

    set_form_options
    @children = @entry.child_entries.in_split_order.includes(entryable: :tags)
    set_refunds
  end

  def update
    resolve_to_parent!

    unless @entry.split_parent?
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end

    splits = build_splits

    # A concurrent unsplit or edit can land between the check above and here. Refunds on the
    # parts move to the parts the dialog names.
    done = if params.dig(:split, :refund_parts).present?
      @entry.resplit_refunded!(splits, refund_parts: refund_parts_param)
    else
      @entry.resplit!(splits)
    end

    unless done
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end

    @entry.sync_account_later

    redirect_to transactions_path, notice: t("splits.update.success")
  rescue Entry::SplitPartTransferredError
    redirect_to transactions_path, alert: t("splits.edit.part_transferred")
  rescue ActiveRecord::RecordInvalid => e
    redirect_to transactions_path, alert: e.message
  end

  def destroy
    resolve_to_parent!

    unless @entry.split_parent?
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end

    # The parts' refunds move back to the purchase, when the user can write to all their accounts.
    unless @entry.unsplit_once!(keep_refunds: true)
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end
    @entry.sync_account_later

    redirect_to transactions_path, notice: t("splits.destroy.success")
  rescue Entry::SplitPartTransferredError
    redirect_to transactions_path, alert: t("splits.edit.part_transferred")
  rescue ActiveRecord::RecordInvalid => e
    redirect_to transactions_path, alert: e.message
  end

  private

    def set_entry
      @entry = Current.accessible_entries.find(params[:transaction_id])
    end

    def require_split_write_permission!
      require_account_permission!(@entry.account, redirect_path: transactions_path)
    end

    def resolve_to_parent!
      @entry = @entry.parent_entry if @entry.split_child?
    end

    def split_params
      params.require(:split).permit(splits: [ :part_id, :name, :amount, :category_id, :merchant_id, :excluded, tag_ids: [] ])
    end

    # The confirmed refunds of the purchase, or of its parts when it is split,
    # each with the part it is on, for the dialog's Refunds section. Only refunds
    # in accounts the user can write to are listed; the rest stay where they are.
    def set_refunds
      children = @children || @entry.child_entries.in_split_order.to_a
      purchase_ids = children.any? ? children.map(&:entryable_id) : [ @entry.entryable_id ]
      writable = Account.writable_by(Current.user).select(:id)
      @refund_entries = Entry.where(entryable_type: "Transaction", account_id: writable)
        .where(entryable_id: Refund.confirmed.where(outflow_transaction_id: purchase_ids).select(:inflow_transaction_id))
        .includes(:account).order(:date, :id).to_a
      @refund_part_indexes = children.any? ? @entry.refund_part_indexes(children) : {}
    end

    # Refund transaction id => the position of its part among the submitted
    # rows, or "unlink". The form names a part by its row key, which for an
    # added row is a timestamp, so the key is turned into a position here.
    def refund_parts_param
      raw = params.dig(:split, :refund_parts)
      return {} unless raw.respond_to?(:to_unsafe_h)

      rows = split_params[:splits]
      row_keys = rows.respond_to?(:keys) ? rows.keys.map(&:to_s) : []
      raw.to_unsafe_h.to_h do |refund_id, row_key|
        [ refund_id.to_s, row_key.to_s == "unlink" ? "unlink" : row_keys.index(row_key.to_s) ]
      end
    end

    def set_form_options
      @categories = grouped_categories
      @merchants = Current.family.available_merchants_for(Current.user).with_attached_logo.alphabetically
      @tags = Current.family.tags.alphabetically
    end

    # Builds Entry#split! input from submitted params. Category, merchant and tag ids are
    # re-scoped to the current family (Entry::SplitReferences, shared with rule-driven splits)
    # rather than trusted, so a crafted request can't attach another family's records.
    def build_splits
      references = Entry::SplitReferences.for_user(Current.family, Current.user)

      raw_splits = split_params[:splits] || []
      raw_splits = raw_splits.values if raw_splits.respond_to?(:values)

      raw_splits.map do |s|
        {
          part_id: s[:part_id],
          name: s[:name],
          amount: s[:amount].to_d * -1,
          excluded: s[:excluded],
          **references.scope(category_id: s[:category_id], merchant_id: s[:merchant_id], tag_ids: s[:tag_ids])
        }
      end
    end

    def grouped_categories
      Current.family.categories.alphabetically_by_hierarchy
    end
end
