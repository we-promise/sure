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

    @candidates = candidates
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
    @members = @reimbursement.members_in(Current.accessible_entries)

    # Saving replaces every member, so the form has to show them all.
    if @members.size < @reimbursement.reimbursement_entries.count
      redirect_to transactions_path, alert: t("reimbursements.hidden_members")
      return
    end

    @candidates = candidates
  end

  def update
    entries = writable_entries(selected_entry_ids)
    return unless entries

    member_entries = []
    @reimbursement.regroup!(entries: entries, shares: share_params, authorize: ->(locked) {
      member_entries = locked
      writable?(locked)
    })
    sync_accounts_later(entries + member_entries)

    redirect_to transactions_path, notice: t(".success")
  rescue ActiveRecord::RecordInvalid => e
    redirect_to transactions_path, alert: e.record.errors.full_messages.to_sentence
  rescue Reimbursement::NotAuthorized
    redirect_to transactions_path, alert: t("accounts.not_authorized")
  rescue Entry::SplitPartTransferredError
    redirect_to transactions_path, alert: t("reimbursements.part_transferred")
  end

  def destroy
    member_entries = []
    @reimbursement.ungroup!(authorize: ->(locked) {
      member_entries = locked
      writable?(locked)
    })
    sync_accounts_later(member_entries)

    redirect_to transactions_path, notice: t(".success")
  rescue Reimbursement::NotAuthorized
    redirect_to transactions_path, alert: t("accounts.not_authorized")
  rescue Entry::SplitPartTransferredError
    redirect_to transactions_path, alert: t("reimbursements.part_transferred")
  end

  private
    def set_entry
      @entry = Current.accessible_entries.find(params[:transaction_id])
    end

    def set_reimbursement
      @reimbursement = @entry.owning_reimbursement

      redirect_to transactions_path, alert: t("reimbursements.not_grouped") unless @reimbursement
    end

    # On a search, the reloaded dialog carries the unsaved draft: transactions ticked before
    # it stay listed and ticked whatever it matched, and typed amounts stay typed.
    def candidates
      @checked_ids = selected_entry_ids if draft?
      @draft_shares = draft_share_values if draft?

      found = Reimbursement.candidates_for(@entry, scope: Current.accessible_entries, search: params[:q], limit: candidate_limit + 1).to_a
      @more_candidates = found.size > candidate_limit
      found = found.first(candidate_limit)
      return found unless draft?

      listed_ids = [ @entry.id, *@members&.map(&:entry_id) ]
      ticked = Current.accessible_entries.where(id: @checked_ids).where.not(id: listed_ids).includes(:account).to_a
      ticked + (found - ticked)
    end

    # "Show more" raises the limit a page at a time. The date window bounds how far it goes.
    def candidate_limit
      page = Reimbursement::CANDIDATE_LIMIT
      @candidate_limit ||= [ params[:limit].to_i / page * page, page ].max
    end
    helper_method :candidate_limit

    def draft?
      params.dig(:reimbursement, :draft).present?
    end

    def draft_share_values
      shares = params.fetch(:reimbursement, {}).permit(shares: {})[:shares] || {}
      shares.to_h.compact_blank
    end

    def selected_entry_ids
      Array(params.dig(:reimbursement, :entry_ids)).compact_blank
    end

    # Reimbursed amount per outflow entry id.
    def share_params
      shares = params.fetch(:reimbursement, {}).permit(shares: {})[:shares] || {}
      shares.to_h.compact_blank.transform_values(&:to_d)
    end

    # Loads the entries the user may see and checks they may write to every account involved.
    # Returns nil after redirecting when they may not.
    def writable_entries(ids)
      ids = ids.uniq
      entries = Current.accessible_entries.where(id: ids).includes(:account).to_a

      if entries.size != ids.size
        redirect_to transactions_path, alert: t("reimbursements.not_found")
        return
      end

      accounts = entries.map(&:account).uniq
      return nil unless accounts.all? { |account| require_account_permission!(account, redirect_path: transactions_path) }

      entries
    end

    # Whether the user may see `entries` and write to each of their accounts. Used for the
    # members, which regroup! and ungroup! only know once they hold the group's lock.
    def writable?(entries)
      ids = entries.map(&:id)

      Current.accessible_entries.where(id: ids).count == ids.size &&
        entries.map(&:account).uniq.all? { |account| AccountPolicy.new(Current.user, account).permits?(:write) }
    end

    def sync_accounts_later(entries)
      entries.uniq(&:account_id).each(&:sync_account_later)
    end
end
