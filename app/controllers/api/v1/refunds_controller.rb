# frozen_string_literal: true

# Links money coming in to the purchase it refunds, and unlinks it. Nested
# under the refund: /api/v1/transactions/:transaction_id/refund. The rules are
# the refund dialog's (Refund.link!, RefundsController): write access to both
# accounts, and Preview features for linking but not for unlinking.
class Api::V1::RefundsController < Api::V1::BaseController
  include Api::V1::TransactionLookup

  before_action :ensure_write_scope
  before_action :set_transaction
  before_action :ensure_account_write_permission
  before_action :require_preview_features_for_api, only: :create

  # POST /api/v1/transactions/:transaction_id/refund
  def create
    purchase = find_purchase
    return render_not_found("Purchase not found") unless purchase
    return unless require_api_account_permission!(purchase.entry.account, :write)

    Refund.link!(refund: @transaction, purchase: purchase)
    render_transaction(status: :created)
  rescue ActiveRecord::RecordInvalid => e
    errors = e.record.errors.full_messages
    render json: { error: "validation_failed", message: errors.to_sentence, errors: errors }, status: :unprocessable_entity
  end

  # DELETE /api/v1/transactions/:transaction_id/refund
  def destroy
    link = Refund::VisibleLinks.new([ @transaction.id ], user: current_resource_owner).link_for_refund(@transaction)
    return render_not_found("Transaction is not linked as a refund") unless link
    return unless require_api_account_permission!(link.purchase_entry.account, :write)

    # Remembered like "Not a refund", so the pair isn't suggested again.
    link.reject!
    render_transaction
  end

  private
    def ensure_write_scope
      authorize_scope!(:write)
    end

    def set_transaction
      load_accessible_transaction(params[:transaction_id])
    end

    def ensure_account_write_permission
      return if performed?

      require_api_account_permission!(@entry.account, :write)
    end

    def require_preview_features_for_api
      return if performed? || current_resource_owner.preview_features_enabled?

      render_json({ error: "feature_disabled", message: "Preview features are not enabled for this user" }, status: :forbidden)
    end

    def find_purchase
      id = params.expect(refund: [ :purchase_transaction_id ])[:purchase_transaction_id]
      return unless valid_uuid?(id)

      current_resource_owner.family.transactions
        .joins(entry: :account)
        .merge(Account.accessible_by(current_resource_owner))
        .find_by(id: id)
    end

    def render_transaction(status: :ok)
      @transaction = Transaction.find(@transaction.id)
      render "api/v1/transactions/show", status: status
    end

    def render_not_found(message)
      render json: { error: "not_found", message: message }, status: :not_found
    end
end
