class SplitsController < ApplicationController
  before_action :set_entry
  before_action :require_split_write_permission!, only: %i[create update destroy]

  class InvalidShares < StandardError; end

  def new
    set_form_options
    @previous_split = Entry::PreviousSplit.for(@entry, scope: Current.accessible_entries)
    @rows = @previous_split.rows if params[:repeat].present? && @previous_split
    @rows ||= [
      { name: @entry.name, category_id: @entry.entryable.try(:category_id) },
      { name: t("splits.new.others_name", name: @entry.name) }
    ]
  end

  def create
    unless @entry.transaction.splittable?
      redirect_back_or_to transactions_path, alert: t("splits.create.not_splittable")
      return
    end

    # Asked before splitting: rules never match a transaction once it is split.
    suggest_rule = suggest_split_rule?

    # A rule run, an API request or a double submit can split it between the check above and
    # here; split_once! re-checks under a lock.
    unless @entry.split_once!(build_splits)
      redirect_back_or_to transactions_path, alert: t("splits.create.not_splittable")
      return
    end
    @entry.sync_account_later
    flash[:cta] = { type: "split_rule", entry_id: @entry.id } if suggest_rule

    redirect_back_or_to transactions_path, notice: t("splits.create.success")
  rescue InvalidShares
    redirect_back_or_to transactions_path, alert: t("splits.create.invalid_shares")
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
    @rows = @entry.child_entries.in_split_order.includes(entryable: :tags).map do |child|
      {
        name: child.name,
        amount: child.amount * @entry.split_direction,
        category_id: child.entryable.try(:category_id),
        # Blank means "the transaction's merchant", which is what an inherited one is.
        merchant_id: child.entryable.try(:merchant_id).then { |id| id unless id == @entry.entryable.try(:merchant_id) },
        tag_ids: child.entryable.try(:tag_ids) || []
      }
    end
  end

  def update
    resolve_to_parent!

    unless @entry.split_parent?
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end

    splits = build_splits

    # A concurrent unsplit or edit can land between the check above and here.
    unless @entry.resplit!(splits)
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end

    @entry.sync_account_later

    redirect_to transactions_path, notice: t("splits.update.success")
  rescue Entry::SplitPartTransferredError
    redirect_to transactions_path, alert: t("splits.edit.part_transferred")
  rescue InvalidShares
    redirect_to transactions_path, alert: t("splits.create.invalid_shares")
  rescue ActiveRecord::RecordInvalid => e
    redirect_to transactions_path, alert: e.message
  end

  def destroy
    resolve_to_parent!

    unless @entry.split_parent?
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end

    unless @entry.unsplit_once!
      redirect_to transactions_path, alert: t("splits.edit.not_split")
      return
    end
    @entry.sync_account_later

    redirect_to transactions_path, notice: t("splits.destroy.success")
  rescue Entry::SplitPartTransferredError
    redirect_to transactions_path, alert: t("splits.edit.part_transferred")
  end

  private

    def suggest_split_rule?
      !Current.user.guest? && !Current.user.rule_prompts_snoozed? && @entry.transaction.eligible_for_split_rule?
    end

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
      params.require(:split).permit(splits: [ :name, :type, :amount, :share, :category_id, :merchant_id, :excluded, tag_ids: [] ])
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

      amounts = percentage_amounts(raw_splits, references)

      raw_splits.each_with_index.map do |s, index|
        {
          name: s[:name],
          amount: amounts ? amounts[index] : s[:amount].to_d * @entry.split_direction,
          excluded: s[:excluded],
          **references.scope(category_id: s[:category_id], merchant_id: s[:merchant_id], tag_ids: s[:tag_ids])
        }
      end
    end

    # Signed amounts for a split with percentage rows, worked out exactly as split rules do it
    # (fixed amounts come off first, the percentages divide the rest and the last one takes the
    # rounding). Nil when every row is an amount.
    def percentage_amounts(rows, references)
      percentages, fixed = rows.partition { |row| row[:type] == "percentage" }
      return if percentages.empty?

      shares = percentages.map { |row| row[:share].to_d }
      total_is_100 = (shares.sum - 100).abs <= Rule::ActionExecutor::SplitTransaction::PERCENTAGE_TOTAL_TOLERANCE
      raise InvalidShares unless shares.all?(&:positive?) && total_is_100 && fixed.all? { |row| row[:amount].present? }

      config = {
        "splits" => rows.map do |row|
          percentage = row[:type] == "percentage"
          { "type" => percentage ? "percentage" : "fixed", "share" => percentage ? row[:share] : row[:amount] }
        end
      }
      splits = Rule::ActionExecutor::SplitTransaction.build_splits(
        config, @entry.amount, references, precision: @entry.split_amount_precision
      )
      raise InvalidShares unless splits

      splits.pluck(:amount)
    end

    def grouped_categories
      Current.family.categories.alphabetically_by_hierarchy
    end
end
