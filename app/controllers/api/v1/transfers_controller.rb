# frozen_string_literal: true

class Api::V1::TransfersController < Api::V1::BaseController
  include Pagy::Backend
  include Api::V1::TransferDecisionFiltering

  before_action :ensure_read_scope, only: %i[index show]
  before_action :ensure_write_scope, only: %i[match destroy]
  before_action :set_transfer, only: :show

  def index
    transfers_query = apply_transfer_decision_filters(transfers_scope, status_model: Transfer).order(created_at: :desc)
    @per_page = safe_per_page_param

    @pagy, @transfers = pagy(
      transfers_query,
      page: safe_page_param,
      limit: @per_page
    )

    render :index
  rescue Api::V1::TransferDecisionFiltering::InvalidFilterError => e
    render_validation_error(e.message)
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

    transaction = writable_transaction(match_params[:transaction_id])
    return render_not_found("Transaction not found") unless transaction

    if match_params[:counterpart_transaction_id].present?
      counterpart = writable_transaction(match_params[:counterpart_transaction_id])
      return render_not_found("Counterpart transaction not found") unless counterpart
    else
      account = writable_account(match_params[:target_account_id])
      return render_not_found("Account not found") unless account
    end

    if (existing = transaction.transfer)
      return render_validation_error("The transaction is already part of a transfer") unless same_pair?(existing, transaction, counterpart, account)

      # Marking a pending auto-match as a transfer confirms it.
      existing.confirm! if existing.pending?
      @transfer = existing.reload
      return render :show, status: :ok
    end

    return render_validation_error("The counterpart transaction is already part of a transfer") if counterpart&.transfer

    matcher = Transfer::Matcher.new(transaction)
    @transfer = counterpart ? matcher.match_with!(counterpart) : matcher.match_to_account!(account)
    render :show, status: :created
  rescue Transfer::Matcher::Error => e
    render_json({ error: "validation_failed", code: e.code.to_s, message: e.message }, status: :unprocessable_entity)
  end

  # Unlinks a transfer. Both transactions stay, with their kinds restored. By
  # default the pair is also recorded as rejected so auto-matching does not
  # suggest it again; reject=false only unlinks.
  def destroy
    reject = params[:reject].nil? || ActiveModel::Type::Boolean.new.cast(params[:reject])

    unlinked = Transfer.uncached do
      Transfer.transaction do
        transfer = writable_transfers.lock.find_by(id: params[:id]) if valid_uuid?(params[:id])
        next false unless transfer

        reject ? transfer.reject! : transfer.destroy!
        true
      end
    end

    return render_not_found("Transfer not found") unless unlinked

    head :no_content
  end

  private

    def set_transfer
      raise ActiveRecord::RecordNotFound unless valid_uuid?(params[:id])

      @transfer = transfers_scope.find(params[:id])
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

    def writable_transactions
      current_resource_owner.family.transactions
        .joins(entry: :account)
        .merge(Account.writable_by(current_resource_owner))
    end

    def writable_transaction(id)
      return nil unless valid_uuid?(id)

      writable_transactions.find_by(id: id)
    end

    def writable_account(id)
      return nil unless valid_uuid?(id)

      current_resource_owner.family.accounts.visible.writable_by(current_resource_owner).find_by(id: id)
    end

    def writable_transfers
      ids = writable_transactions.select(:id)
      Transfer.where(inflow_transaction_id: ids, outflow_transaction_id: ids)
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
