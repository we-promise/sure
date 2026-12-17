class ReimbursementsController < ApplicationController
  # Ungrouping stays available so a user who leaves the preview can still undo a group.
  before_action :require_preview_features!, except: :destroy
  before_action :set_entry
  before_action :set_reimbursement, only: %i[edit update destroy]

  def new
    if @entry.owning_reimbursement
      redirect_to edit_transaction_reimbursement_path(@entry.split_child? ? @entry.parent_entry : @entry)
      return
    end

    @candidates = Reimbursement.candidates_for(@entry, scope: Current.accessible_entries)
  end

  def create
    entries = writable_entries(selected_entry_ids + [ @entry.id ])
    return unless entries

    Reimbursement.group!(family: Current.family, entries: entries)
    sync_accounts_later(entries)

    redirect_back_or_to transactions_path, notice: t(".success")
  rescue ActiveRecord::RecordInvalid => e
    redirect_back_or_to transactions_path, alert: e.record.errors.full_messages.to_sentence
  end

  def edit
    @members = @reimbursement.reimbursement_entries.includes(entry: :account).sort_by { |member| [ member.inflow? ? 1 : 0, member.entry.date ] }
    @candidates = Reimbursement.candidates_for(@entry, scope: Current.accessible_entries)
  end

  def update
    member_entries = @reimbursement.entries.to_a
    entries = writable_entries(selected_entry_ids, also_check: member_entries)
    return unless entries

    @reimbursement.regroup!(entries: entries, shares: share_params)
    sync_accounts_later(entries + member_entries)

    redirect_to transactions_path, notice: t(".success")
  rescue ActiveRecord::RecordInvalid => e
    redirect_to transactions_path, alert: e.record.errors.full_messages.to_sentence
  end

  def destroy
    member_entries = @reimbursement.entries.to_a
    return unless writable_entries([], also_check: member_entries)

    @reimbursement.ungroup!
    sync_accounts_later(member_entries)

    redirect_to transactions_path, notice: t(".success")
  end

  private
    def set_entry
      @entry = Current.accessible_entries.find(params[:transaction_id])
    end

    def set_reimbursement
      @reimbursement = @entry.owning_reimbursement

      redirect_to transactions_path, alert: t("reimbursements.not_grouped") unless @reimbursement
    end

    def selected_entry_ids
      Array(params.dig(:reimbursement, :entry_ids)).compact_blank
    end

    # Reimbursed amount per outflow entry id.
    def share_params
      shares = params.fetch(:reimbursement, {}).permit(shares: {})[:shares] || {}
      shares.to_h.compact_blank.transform_values(&:to_d)
    end

    # Loads the entries the user may see and checks they may write to every account involved,
    # including `also_check` (members being dropped from or ungrouped with the reimbursement).
    # Returns nil after redirecting when they may not.
    def writable_entries(ids, also_check: [])
      ids = ids.uniq
      entries = Current.accessible_entries.where(id: ids).includes(:account).to_a

      if entries.size != ids.size
        redirect_to transactions_path, alert: t("reimbursements.not_found")
        return
      end

      accounts = (entries + also_check).map(&:account).uniq
      return nil unless accounts.all? { |account| require_account_permission!(account, redirect_path: transactions_path) }

      entries
    end

    def sync_accounts_later(entries)
      entries.uniq(&:account_id).each(&:sync_account_later)
    end
end
