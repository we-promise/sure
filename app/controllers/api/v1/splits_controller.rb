# frozen_string_literal: true

# Splits a transaction into child transactions that sum to it.
#
# The model has supported this since splits shipped (`Entry#split!` /
# `Entry#unsplit!`), and the web UI exposes it, but the API did not -- and
# `Api::V1::TransactionsController` actively refuses split edits with "Use the
# split editor", which an API consumer cannot reach. These actions close that
# gap using the same model calls the UI makes.
class Api::V1::SplitsController < Api::V1::BaseController
  include Api::V1::TransactionLookup

  NotSplittable = Class.new(StandardError)
  NotSplit = Class.new(StandardError)

  before_action :ensure_read_scope, only: [ :show ]
  before_action :ensure_write_scope, only: [ :create, :update, :destroy ]
  before_action :set_transaction
  before_action :resolve_to_parent
  before_action :ensure_account_write_permission, only: [ :create, :update, :destroy ]

  # GET /api/v1/transactions/:transaction_id/split
  def show
    return render_not_split unless @entry.split_parent?

    render_split
  end

  # POST /api/v1/transactions/:transaction_id/split
  def create
    unless @transaction.splittable?
      return render_unprocessable("Transaction cannot be split", [ @transaction.not_splittable_reason ])
    end

    splits = build_splits
    return if performed?

    # Two concurrent POSTs can both clear the check above; split_once! locks
    # the parent and re-checks, so only one set of children is inserted.
    raise NotSplittable unless @entry.split_once!(splits)
    @entry.sync_account_later
    @entry.reload

    render_split status: :created
  rescue NotSplittable
    # Reload so the reason reflects what the other caller or a sync did in the meantime
    # (split, excluded, pending, transfer), not the state checked before the lock.
    @entry.reload
    @transaction.reload
    render_unprocessable("Transaction cannot be split", [ @transaction.not_splittable_reason ])
  rescue ActiveRecord::RecordInvalid => e
    render_unprocessable(e.message)
  end

  # PATCH/PUT /api/v1/transactions/:transaction_id/split
  #
  # Replaces the existing children. They are destroyed and recreated, exactly as
  # the web UI does it, so anything set on a child afterwards -- a category, an
  # exclusion -- is NOT carried over. Send the full set you want. Attachment
  # links are kept: with the child whose `id` is sent back, else on the parent.
  # The children get new ids, so repeating a request that sent ids is refused.
  def update
    return render_not_split unless @entry.split_parent?

    splits = build_splits
    return if performed?

    # The split_parent? test above runs before the lock, so a concurrent DELETE can unsplit in
    # between; resplit! re-checks under the lock instead of resurrecting the split.
    raise NotSplit unless @entry.resplit!(splits)
    @entry.sync_account_later
    @entry.reload

    render_split
  rescue NotSplit
    render_not_split
  rescue Entry::SplitPartTransferredError, Entry::SplitPartsChangedError, ActiveRecord::RecordInvalid => e
    render_unprocessable(e.message)
  end

  # DELETE /api/v1/transactions/:transaction_id/split
  def destroy
    return render_not_split unless @entry.split_parent?

    raise NotSplit unless @entry.unsplit_once!
    @entry.sync_account_later

    head :no_content
  rescue NotSplit
    render_not_split
  rescue Entry::SplitPartTransferredError, ActiveRecord::RecordInvalid => e
    render_unprocessable(e.message)
  end

  private

    def ensure_write_scope
      authorize_scope!(:write)
    end

    # The token scope says what the KEY may do; this says what its owner may do
    # to this account. `Account.accessible_by` admits every share, read-only
    # ones included, so without this a read-only share could rewrite someone
    # else's transaction.
    def ensure_account_write_permission
      return if performed?

      require_api_account_permission!(@entry.account, :write)
    end

    def set_transaction
      load_accessible_transaction(params[:transaction_id])
    end

    # Loaded from the Transaction side because that is the direction the
    # transaction partial reads in (transaction.entry.account). Preloading
    # child_entries.entryable does not help: the polymorphic pair has no
    # inverse, so each child would reload its entry and account.
    def render_split(status: :ok)
      @children = Transaction
        .joins(:entry)
        .where(entries: { parent_entry_id: @entry.id })
        .preload(
          { entry: :account },
          :category, :merchant, :tags, :attachment_links,
          transfer_as_outflow: { inflow_transaction: { entry: :account } },
          transfer_as_inflow: { outflow_transaction: { entry: :account } }
        )
        .order("entries.created_at")
      # A split child is never splittable, so none of them can be a split parent.
      @split_parent_entry_ids = Set.new

      render :show, status: status
    end

    # Addressing a child by id resolves to its parent, so a caller holding any
    # id from the split can operate on it. Mirrors the web controller.
    def resolve_to_parent
      return if performed?
      return unless @entry&.split_child?

      @entry = @entry.parent_entry
      @transaction = @entry.transaction
    end

    # Amounts use the SAME sign convention as the parent's `amount`, which is
    # what `GET /api/v1/transactions/:id` returns. The web controller negates
    # what its form submits; that is a property of the form, not of the model,
    # and an API that flipped the sign of its input would contradict the
    # transaction endpoints it sits beside.
    def build_splits
      raw = params.dig(:split, :splits)
      raw = raw.values if raw.respond_to?(:values)

      Entry::SplitParts.parse(raw, entry: @entry, references: split_references)
    rescue Entry::SplitParts::Invalid => e
      render_unprocessable(e.message)
      nil
    end

    # Transaction's belongs_to :category and :merchant are unscoped, so a known UUID from another
    # family would be accepted and then serialized back to the caller. The same rules as the web
    # split editor apply: family categories and tags, and any merchant the user can see.
    def split_references
      @split_references ||= Entry::SplitReferences.for_user(current_resource_owner.family, current_resource_owner)
    end


    def render_not_split
      render json: {
        error: "not_found",
        message: "Transaction is not split"
      }, status: :not_found
    end

    def render_unprocessable(message, errors = nil)
      render json: {
        error: "validation_failed",
        message: message,
        errors: errors || [ message ]
      }, status: :unprocessable_entity
    end
end
