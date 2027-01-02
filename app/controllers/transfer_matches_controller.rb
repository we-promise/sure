class TransferMatchesController < ApplicationController
  before_action :set_entry

  def new
    # Preloaded for the logo selects, which call Account#logo_url per option.
    @accounts = Current.family.accounts.writable_by(Current.user).visible.alphabetically.where.not(id: @entry.account_id)
      .includes(:account_providers, logo_attachment: :blob)
    @candidate_entries = writable_candidate_entries
    # Named in the form only when the dialog shows its other side.
    suggestion = @entry.transaction.transfer
    @suggestion = suggestion if suggestion&.pending? && @candidate_entries.any? { |entry| [ suggestion.inflow_transaction_id, suggestion.outflow_transaction_id ].include?(entry.entryable_id) }
  end

  def create
    return unless require_account_permission!(@entry.account, redirect_path: transactions_path)

    target_account = resolve_target_account
    return unless require_account_permission!(target_account, redirect_path: transactions_path)

    @transfer = build_transfer
    Transfer.transaction do
      replace_suggestion!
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
  rescue ActiveRecord::RecordInvalid => e
    # Such as a transaction linked to a refund, which can't be a transfer leg.
    redirect_back_or_to transactions_path, alert: e.record.errors.full_messages.to_sentence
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
    def set_entry
      @entry = Current.accessible_entries.find(params[:transaction_id])
    end

    # Counterpart entries of the family-wide candidates, in candidate order and
    # limited to accounts the user can write to (create would reject the others
    # anyway). The suggested one stays when its account has been disabled since,
    # or the dialog would preselect another transaction in its place.
    def writable_candidate_entries
      counterpart_ids = @entry.transaction.transfer_match_candidates.map do |candidate|
        @entry.amount.negative? ? candidate.outflow_transaction_id : candidate.inflow_transaction_id
      end

      transfer = @entry.transaction.transfer
      suggested_ids = transfer&.pending? ? [ transfer.inflow_transaction_id, transfer.outflow_transaction_id ] : []
      writable_ids = Current.family.accounts.writable_by(Current.user).where.not(id: @entry.account_id).select(:id)

      candidates = Entry.where(entryable_type: "Transaction", entryable_id: counterpart_ids)
      entries_by_transaction_id = candidates.where(account_id: @accounts.map(&:id))
        .or(candidates.where(entryable_id: suggested_ids, account_id: writable_ids))
        .includes(account: [ :account_providers, { logo_attachment: :blob } ])
        .index_by(&:entryable_id)

      counterpart_ids.filter_map { |id| entries_by_transaction_id[id] }
    end

    # Choosing another counterpart than the suggested one drops the suggestion,
    # which holds this transaction. Not recorded as rejected, as the match made
    # instead already keeps the pair from coming back. Locked before the legs,
    # the order a confirm takes them. Only what the user added to it stops this:
    # a sync gives some legs a kind of their own, such as a loan payment.
    # A dialog that showed a suggestion names it, and is refused once that one
    # was turned down, replaced or confirmed as another match meanwhile.
    def replace_suggestion!
      leg = @entry.transaction
      current = Transfer.where(inflow_transaction_id: leg.id).or(Transfer.where(outflow_transaction_id: leg.id)).lock.first
      reviewed_id = transfer_match_params[:suggested_transfer_id].presence
      refuse_match!(:suggestion_changed) if reviewed_id && !(current&.id == reviewed_id && (current.pending? || current == @transfer))
      return if current.nil? || current.confirmed? || current == @transfer

      refuse_match!(:suggestion_edited) if current.notes.present? || current.fee_transactions.any?
      current.destroy!
    end

    def refuse_match!(reason)
      @transfer.errors.add(:base, reason)
      raise ActiveRecord::RecordInvalid, @transfer
    end

    def transfer_match_params
      params.require(:transfer_match).permit(:method, :matched_entry_id, :target_account_id, :suggested_transfer_id)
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
