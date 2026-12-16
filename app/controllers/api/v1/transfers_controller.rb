# frozen_string_literal: true

class Api::V1::TransfersController < Api::V1::BaseController
  include Pagy::Backend
  include Api::V1::TransferDecisionScoping

  before_action :ensure_read_scope, only: %i[index show]
  before_action :ensure_write_scope, only: %i[match destroy]
  before_action :set_transfer, only: :show
  before_action :set_search, only: :index

  def index
    @per_page = safe_per_page_param
    @pagy, @transfers = pagy(
      @search.transfers_scope.order(created_at: :desc),
      page: safe_page_param,
      limit: @per_page
    )

    render :index
  end

  def show
    render :show
  end

  # Marks a transaction as a transfer: links it to an existing transaction
  # (counterpart_transaction_id) or books the other side in an account
  # (target_account_id), as the web's "Match transfer" form does. Both sides
  # must be in accounts the caller can write to.
  def match
    if match_params[:counterpart_transaction_id].present? == match_params[:target_account_id].present?
      return render_validation_error("Pass exactly one of counterpart_transaction_id or target_account_id")
    end

    transaction = matchable_transaction(match_params[:transaction_id])
    return render_not_found("Transaction not found") unless transaction

    if match_params[:counterpart_transaction_id].present?
      counterpart = matchable_transaction(match_params[:counterpart_transaction_id])
      return render_not_found("Counterpart transaction not found") unless counterpart
    else
      account = accessible_account(match_params[:target_account_id])
      return render_not_found("Account not found") unless account
    end

    target_account = counterpart ? counterpart.entry.account : account
    return unless require_api_account_permission!(transaction.entry.account)
    return unless require_api_account_permission!(target_account)

    if (existing = transaction.transfer)
      return render_validation_error("The transaction is already part of a transfer") unless same_pair?(existing, transaction, counterpart, account)

      return render_existing_transfer(existing)
    end

    if (existing = counterpart&.transfer)
      # The pair may have been linked since the transaction's transfer lookup.
      if transaction.id.in?([ existing.inflow_transaction_id, existing.outflow_transaction_id ])
        return render_existing_transfer(existing)
      end

      return render_validation_error("The counterpart transaction is already part of a transfer")
    end

    matcher = Transfer::Matcher.new(transaction)
    @transfer = counterpart ? matcher.match_with!(counterpart) : matcher.match_to_account!(account)

    # A new counterpart for an outflow is a deposit booked on the target
    # account, which can resolve its transfer pledge, as in the web form.
    GoalPledge::Reconciler.run_after_commit(@transfer.inflow_transaction.entry) if account && transaction.entry.amount.positive?

    render :show, status: :created
  rescue Transfer::Matcher::Error => e
    # A concurrent request may have linked the same pair since the check
    # above; that is the same outcome as an already linked pair.
    if e.code.in?(%i[already_linked invalid_transfer])
      existing = Transfer.uncached { transaction.reload.transfer }
      return render_existing_transfer(existing) if existing && same_pair?(existing, transaction, counterpart, account)
    end

    render_json({ error: "validation_failed", code: e.code.to_s, message: e.message }, status: :unprocessable_entity)
  end

  # Unlinks a transfer. Both transactions stay. For a confirmed transfer their
  # transfer kinds reset to standard; a pending match never changed them. By
  # default the pair is also recorded as rejected so auto-matching does not
  # suggest it again; reject=false only unlinks.
  def destroy
    raw_reject = params[:reject]
    reject = raw_reject.nil? || raw_reject == "" || ActiveModel::Type::Boolean.new.cast(raw_reject)
    accounts = []
    had_fees = false

    outcome = Transfer.uncached do
      Transfer.transaction do
        transfer = accessible_transfers.lock.find_by(id: params[:id]) if valid_uuid?(params[:id])
        next :not_found unless transfer

        legs = [ transfer.from_account, transfer.to_account ].compact.uniq
        next :forbidden unless legs.all? { |leg| require_api_account_permission!(leg, resource: "transfer") }

        fee_transactions = transfer.fee_transactions.to_a
        had_fees = fee_transactions.any?
        accounts = (legs + fee_transactions.map { |t| t.entry.account }).compact.uniq

        reject ? transfer.reject! : transfer.destroy!
        :unlinked
      end
    end

    return if outcome == :forbidden
    return render_not_found("Transfer not found") if outcome == :not_found

    # Deleting the fee transactions changes balances.
    accounts.each(&:sync_later) if had_fees

    head :no_content
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed, ActiveRecord::RecordNotUnique => e
    render_validation_error(e.message)
  end

  private

    def set_transfer
      raise ActiveRecord::RecordNotFound unless valid_uuid?(params[:id])

      @transfer = transfers_scope.find(params[:id])
    end

    def set_search
      @search = transfer_decision_search(transfers_scope, status: enum_filter_param(:status, Transfer.statuses.keys))
    end

    def transfers_scope
      transfer_decision_scope(Transfer)
    end

    def ensure_write_scope
      authorize_scope!(:write)
    end

    def match_params
      params.permit(:transaction_id, :counterpart_transaction_id, :target_account_id)
    end

    # Transactions in family accounts the caller can see. Writing needs
    # require_api_account_permission! on top, so a read-only share is a 403.
    def accessible_transactions
      current_resource_owner.family.transactions
        .joins(entry: :account)
        .merge(Account.accessible_by(current_resource_owner))
    end

    # Only accounts that are not hidden take part in a new match, as for
    # target_account_id.
    def matchable_transaction(id)
      return nil unless valid_uuid?(id)

      accessible_transactions.merge(Account.visible).find_by(id: id)
    end

    def accessible_account(id)
      return nil unless valid_uuid?(id)

      current_resource_owner.family.accounts.visible.accessible_by(current_resource_owner).find_by(id: id)
    end

    def accessible_transfers
      ids = accessible_transactions.select(:id)
      Transfer.where(inflow_transaction_id: ids, outflow_transaction_id: ids)
    end

    # Matching an already linked pair again is a 200. Marking a pending
    # auto-match as a transfer confirms it.
    def render_existing_transfer(existing)
      if existing.pending?
        existing.confirm!
        existing.sync_account_later
      end

      @transfer = existing.reload
      render :show, status: :ok
    rescue ActiveRecord::RecordInvalid => e
      render_validation_error(e.message, e.record.errors.full_messages)
    end

    def same_pair?(transfer, transaction, counterpart, account)
      other = transfer.inflow_transaction_id == transaction.id ? transfer.outflow_transaction : transfer.inflow_transaction
      return false if other.nil?

      counterpart ? other.id == counterpart.id : other.entry.account_id == account.id
    end

    def render_not_found(message)
      render_json({ error: "not_found", message: message }, status: :not_found)
    end
end
