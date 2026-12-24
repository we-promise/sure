class AutoMatchesController < ApplicationController
  layout "settings"

  # The toggle is family-wide and turning it off destroys every pending
  # suggestion, including ones between other members' private accounts.
  before_action :require_admin!, only: :update_settings

  def index
    @family = Current.family
    @active_tab = params[:tab] == "refunds" ? "refunds" : "transfers"
    scope = Transfer.pending
      .where(inflow_transaction_id: accessible_transaction_ids)
      .where(outflow_transaction_id: accessible_transaction_ids)
      .includes(inflow_transaction: [ { entry: :account }, :merchant ], outflow_transaction: [ { entry: :account }, :merchant ])
      .order(created_at: :desc)
    # Page links name their tab: it may have been switched since the render.
    @pagy, @pending_transfers = pagy(scope, limit: safe_per_page, params: { tab: "transfers" })
    # Confirm/reject write to both legs (TransfersController#update), so a
    # read-only sharer -- accessible but not writable -- would see dead CTAs
    # that just bounce with a flash. Precompute which accounts they can
    # actually write to, mirroring TransfersController#show's writable check.
    @writable_account_ids = Account.writable_by(Current.user).where(family: @family).ids.to_set

    refund_scope = Refund.suggestions_for(Current.user)
      .where(inflow_transaction_id: @family.transactions.select(:id))
      .joins(inflow_transaction: :entry)
      .includes(inflow_transaction: [ { entry: :account }, :merchant ], outflow_transaction: [ { entry: :account }, :merchant ])
      .order("entries.date DESC, refunds.id")
    @refunds_pagy, @refund_suggestions = pagy(refund_scope, limit: safe_per_page, page_param: :refunds_page, params: { tab: "refunds" })
  end

  def update_settings
    was_disabled = Current.family.auto_match_transfers_disabled?
    now_disabled = nil

    # One transaction, so a failed cleanup doesn't leave auto match off with
    # some suggestions still pending.
    Family.transaction do
      Current.family.update!(auto_match_settings_params)
      now_disabled = Current.family.auto_match_transfers_disabled?
      cleanup_pending_auto_matches! if !was_disabled && now_disabled
    end
    # Re-enabling should have an immediate effect rather than waiting for the
    # next scheduled sync -- run the (potentially slow, family-wide) match
    # scan in the background instead of blocking this request.
    AutoMatchTransfersJob.perform_later(Current.family) if was_disabled && !now_disabled

    respond_to do |format|
      format.html do
        flash[:notice] = t(".settings_updated")
        redirect_to auto_matches_path(tab: ("refunds" if params.key?(:refund_suggestions_enabled)))
      end
    end
  end

  def bulk_update
    status = bulk_update_params[:status]
    transfer_ids = Array(bulk_update_params[:transfer_ids]).reject(&:blank?)

    unless %w[confirmed rejected].include?(status) && transfer_ids.present?
      redirect_to auto_matches_path, alert: t(".invalid_selection")
      return
    end

    writable_account_ids = Account.writable_by(Current.user).where(family: Current.family).ids.to_set

    transfers = Transfer.pending
      .where(id: transfer_ids)
      .where(inflow_transaction_id: accessible_transaction_ids)
      .where(outflow_transaction_id: accessible_transaction_ids)
      .includes(inflow_transaction: { entry: :account }, outflow_transaction: { entry: :account })

    updated_count = 0
    transfers.each do |transfer|
      next unless writable_account_ids.include?(transfer.from_account&.id) &&
                  writable_account_ids.include?(transfer.to_account&.id)

      begin
        # Reloads under a row lock, so a match a concurrent request already
        # confirmed or rejected is skipped instead of being resolved twice.
        transfer.with_lock do
          next unless transfer.pending?

          status == "confirmed" ? transfer.confirm! : transfer.reject!
          updated_count += 1
        end
      rescue ActiveRecord::RecordNotFound
        # Already rejected (destroyed) by a concurrent action; skip it and
        # keep going through the rest of the selection.
        next
      end
    end

    notice = status == "confirmed" ? t(".bulk_confirmed", count: updated_count) : t(".bulk_rejected", count: updated_count)
    redirect_to auto_matches_path, notice: notice
  end

  private
    def accessible_transaction_ids
      Current.family.transactions
        .joins(entry: :account)
        .merge(Account.accessible_by(Current.user))
        .select(:id)
    end

    def auto_match_settings_params
      # Each toggle submits only its own setting.
      settings = %i[auto_match_transfers_disabled refund_suggestions_enabled]
        .select { |setting| params.key?(setting) }
        .index_with { |setting| params[setting] == "true" }
      # Turning refund suggestions on is a preview feature; turning them off isn't.
      settings.delete(:refund_suggestions_enabled) if settings[:refund_suggestions_enabled] && !preview_features_enabled?
      settings
    end

    # Turning the toggle off stops future matching but previously suggested
    # pending matches would otherwise sit in the list (and on the
    # transaction rows) indefinitely. Destroy rather than reject!: reject!
    # writes a RejectedTransfer row that permanently excludes the pair from
    # future auto-matching (auto_match_transfers! runs with
    # include_rejected: false), which would surprise a user who re-enables
    # the toggle later expecting the same pairs to resurface.
    def cleanup_pending_auto_matches!
      family_transaction_ids = Current.family.transactions.select(:id)
      # Only clean up genuine auto-match suggestions -- both legs still
      # kind == "standard". A pending transfer imported with a kind already
      # set (Family::DataImporter, Demo::Generator) isn't an auto-match
      # suggestion, so the toggle leaves it in place.
      Transfer.pending
        .where(inflow_transaction_id: family_transaction_ids)
        .where(outflow_transaction_id: family_transaction_ids)
        .joins(:inflow_transaction, :outflow_transaction)
        .where(inflow_transaction: { kind: "standard" }, outflow_transaction: { kind: "standard" })
        .find_each(&:destroy!)
    end

    def bulk_update_params
      params.permit(:status, transfer_ids: [])
    end
end
