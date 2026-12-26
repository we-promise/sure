class TransferMatchesController < ApplicationController
  before_action :set_entry

  def new
    # Preloaded for the logo selects, which call Account#logo_url per option.
    @accounts = Current.family.accounts.writable_by(Current.user).visible.alphabetically.where.not(id: @entry.account_id)
      .includes(:account_providers, logo_attachment: :blob)
    @candidate_entries = writable_candidate_entries
    @fee_matches = fee_matches
    if params[:fee_match_id].present?
      @fee_match = @fee_matches.find { |match| match.counterpart.id == params[:fee_match_id] }
      return render :review_fee if @fee_match

      flash.now[:alert] = t(".stale")
    end
  end

  def create
    return unless require_account_permission!(@entry.account, redirect_path: transactions_path)

    target_account = resolve_target_account
    return unless require_account_permission!(target_account, redirect_path: transactions_path)

    return confirm_fee_match if transfer_match_params[:method] == "fee"

    @transfer = build_transfer
    if [ @transfer.inflow_transaction, @transfer.outflow_transaction ].any?(&:matched_transfer_fee?)
      return redirect_back_or_to transactions_path, alert: t("transfers.update.matched_fee")
    end

    Transfer.transaction do
      @transfer.save!
      @transfer.confirm!
    end

    @transfer.sync_account_later

    # A new counterpart for an outflow is a deposit booked on the target
    # account, which can resolve its transfer pledge. Matching two existing
    # entries books nothing new.
    if transfer_match_params[:method] == "new" && @entry.amount.positive?
      GoalPledge::Reconciler.run_after_commit(@transfer.inflow_transaction.entry)
    end

    redirect_back_or_to transactions_path, notice: t(".success")
  end

  # "Not a transfer" on the list's transfer hint.
  def destroy
    return unless require_account_permission!(@entry.account, redirect_path: transactions_path)

    Current.family.dismiss_transfer_hint!(@entry.transaction, user: Current.user)

    respond_to do |format|
      format.turbo_stream { render turbo_stream: turbo_stream.remove(helpers.dom_id(@entry.transaction, :transfer_hint)) }
      format.html { redirect_back_or_to transactions_path }
    end
  end

  private
    def fee_matches
      # An ordinary FX match need not be the transaction the user meant.
      # Only an exact same-currency match takes priority over fee review.
      return [] if @candidate_entries.any? { |candidate| candidate.currency == @entry.currency }

      Transfer::FeeMatch.suggestions(@entry, user: Current.user)
    end

    def confirm_fee_match
      match = Transfer::FeeMatch.suggestions(@entry, user: Current.user).find do |candidate|
        candidate.counterpart.id == transfer_match_params[:matched_entry_id]
      end
      raise Transfer::FeeMatch::Invalid unless match

      transfer = match.confirm!(review: transfer_match_params[:review])
      begin
        transfer.sync_account_later
      rescue StandardError => error
        # The ledger already accepted the match. A retry needs only a refresh.
        Rails.error.report(error, handled: true, context: { transfer_id: transfer.id })
        flash[:alert] = t(".refresh_failed")
      end
      redirect_back_or_to transactions_path, notice: t(".success")
    rescue Transfer::FeeMatch::Invalid
      redirect_back_or_to transactions_path, alert: t("transfer_matches.new.stale")
    end

    def set_entry
      @entry = Current.accessible_entries.find(params[:transaction_id])
    end

    # Counterpart entries of the family-wide candidates, in candidate order and
    # limited to accounts the user can write to (create would reject the others
    # anyway).
    def writable_candidate_entries
      counterpart_ids = @entry.transaction.transfer_match_candidates.map do |candidate|
        @entry.amount.negative? ? candidate.outflow_transaction_id : candidate.inflow_transaction_id
      end

      entries_by_transaction_id = Entry
        .where(entryable_type: "Transaction", entryable_id: counterpart_ids, account_id: @accounts.map(&:id))
        .includes(account: [ :account_providers, { logo_attachment: :blob } ])
        .index_by(&:entryable_id)

      counterpart_ids.filter_map { |id| entries_by_transaction_id[id] }
    end

    def transfer_match_params
      params.require(:transfer_match).permit(:method, :matched_entry_id, :target_account_id, :review)
    end

    def resolve_target_account
      if transfer_match_params[:method] == "new"
        accessible_accounts.find(transfer_match_params[:target_account_id])
      else
        Current.accessible_entries.find(transfer_match_params[:matched_entry_id]).account
      end
    end

    def build_transfer
      if transfer_match_params[:method] == "new"
        target_account = accessible_accounts.find(transfer_match_params[:target_account_id])

        missing_transaction = Transaction.new(
          entry: target_account.entries.build(
            amount: @entry.amount * -1,
            currency: @entry.currency,
            date: @entry.date,
            name: "Transfer to #{@entry.amount.negative? ? @entry.account.name : target_account.name}",
            user_modified: true,
          )
        )

        transfer = Transfer.find_or_initialize_by(
          inflow_transaction: @entry.amount.positive? ? missing_transaction : @entry.transaction,
          outflow_transaction: @entry.amount.positive? ? @entry.transaction : missing_transaction
        )
        transfer.status = "confirmed"
        transfer
      else
        target_transaction = Current.accessible_entries.find(transfer_match_params[:matched_entry_id])

        transfer = Transfer.find_or_initialize_by(
          inflow_transaction: @entry.amount.negative? ? @entry.transaction : target_transaction.transaction,
          outflow_transaction: @entry.amount.negative? ? target_transaction.transaction : @entry.transaction
        )
        transfer.status = "confirmed"
        transfer
      end
    end
end
