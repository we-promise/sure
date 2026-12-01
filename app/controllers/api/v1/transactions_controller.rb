# frozen_string_literal: true

class Api::V1::TransactionsController < Api::V1::BaseController
  include Pagy::Backend
  include Api::V1::TransactionLookup

  NATURES = %w[income expense inflow outflow].freeze
  INVALID_NATURE_MESSAGE = "nature must be one of: #{NATURES.join(", ")}".freeze

  # Ensure proper scope authorization for read vs write access
  before_action :ensure_read_scope, only: [ :index, :show ]
  before_action :ensure_write_scope, only: [ :create, :update, :destroy ]
  before_action :set_transaction, only: [ :show, :update, :destroy ]
  # Outside index's catch-all rescue so a bad filter is a 404/422, not a 500.
  before_action :set_report_filters, only: :index
  before_action :ensure_write_permission, only: [ :update, :destroy ]

  def index
    transactions_query = @budget ? budget_transactions : accessible_transactions

    # Apply filters
    transactions_query = apply_filters(transactions_query)
    transactions_query = apply_report_filters(transactions_query)

    # Apply search
    transactions_query = apply_search(transactions_query) if params[:search].present?

    # Include necessary associations for efficient queries
    transactions_query = transactions_query.includes(
      { entry: :account },
      :category, :merchant, :tags,
      transfer_as_outflow: { inflow_transaction: { entry: :account } },
      transfer_as_inflow: { outflow_transaction: { entry: :account } }
    ).reverse_chronological

    # Handle pagination with Pagy
    @pagy, @transactions = pagy(
      transactions_query,
      page: safe_page_param,
      limit: safe_per_page_param
    )

    # Make per_page available to the template
    @per_page = safe_per_page_param

    @split_parent_entry_ids = split_parent_entry_ids_for(@transactions)

    # Rails will automatically use app/views/api/v1/transactions/index.json.jbuilder
    render :index

  rescue => e
    Rails.logger.error "TransactionsController#index error: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")

    render json: {
      error: "internal_server_error",
      message: "An unexpected error occurred"
    }, status: :internal_server_error
  end

  def show
    # Rails will automatically use app/views/api/v1/transactions/show.json.jbuilder
    render :show

  rescue => e
    Rails.logger.error "TransactionsController#show error: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")

    render json: {
      error: "internal_server_error",
      message: "An unexpected error occurred"
    }, status: :internal_server_error
  end

  def create
    family = current_resource_owner.family

    # Validate account_id is present
    unless account_id_param.present?
      render json: {
        error: "validation_failed",
        message: "Account ID is required",
        errors: [ "Account ID is required" ]
      }, status: :unprocessable_entity
      return
    end

    if idempotency_source_param.present? && idempotency_external_id.blank?
      render json: {
        error: "validation_failed",
        message: "Source requires external_id",
        errors: [ "Source requires external_id" ]
      }, status: :unprocessable_entity
      return
    end

    account = family.accounts.writable_by(current_resource_owner).find(account_id_param)

    if idempotency_key_requested? && (existing_entry = existing_idempotent_entry(account))
      return render_existing_idempotent_entry(existing_entry)
    end

    return render_validation_error(INVALID_NATURE_MESSAGE) if invalid_nature?
    return render_validation_error("tag_ids must be an array of tag ids") if malformed_tag_ids?
    return render_validation_error("Unknown tag id") if unknown_tag_ids?
    return render_validation_error("Unknown category id") if unknown_category_id?
    return render_validation_error("Unknown merchant id") if unknown_merchant_id?

    @entry = account.entries.new(entry_params_for_create)

    if @entry.save
      @entry.lock_saved_attributes!
      @entry.transaction.lock_attr!(:tag_ids) if @entry.transaction.tags.any?
      @entry.mark_user_modified! if user_modified_requested?
      @entry.sync_account_later
      @entry.apply_immediate_rules_later

      @transaction = @entry.transaction
      render :show, status: :created
    else
      render json: {
        error: "validation_failed",
        message: "Transaction could not be created",
        errors: @entry.errors.full_messages
      }, status: :unprocessable_entity
    end

  rescue ActiveRecord::RecordNotUnique
    if idempotency_key_requested? && account && (existing_entry = existing_idempotent_entry(account))
      render_existing_idempotent_entry(existing_entry)
    else
      raise
    end
  rescue => e
    Rails.logger.error "TransactionsController#create error: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")

    render json: {
      error: "internal_server_error",
      message: "An unexpected error occurred"
    }, status: :internal_server_error
  end

  def update
    if @entry.split_child?
      render json: { error: "validation_failed", message: "Split child transactions cannot be edited directly. Use the split editor." }, status: :unprocessable_entity
      return
    end

    if @entry.split_parent? && split_financial_fields_changed?
      render json: { error: "validation_failed", message: "Split parent amount, date, and type cannot be changed directly. Use the split editor." }, status: :unprocessable_entity
      return
    end

    return render_validation_error(INVALID_NATURE_MESSAGE) if invalid_nature?
    # The web UI hides amount and nature on a transfer: one leg alone cannot
    # change them without breaking Transfer#transfer_has_opposite_amounts.
    if @entry.transaction.transfer && transfer_amount_changed?
      return render_validation_error("A transfer's amount and nature cannot be changed through one of its transactions")
    end
    return render_validation_error("tag_ids must be an array of tag ids") if malformed_tag_ids?
    return render_validation_error("Unknown tag id") if tags_provided? && unknown_tag_ids?
    return render_validation_error("Unknown category id") if unknown_category_id?
    return render_validation_error("Unknown merchant id") if unknown_merchant_id?

    rule_input = @entry.rule_input_snapshot
    updated = false

    Entry.transaction do
      if @entry.update(entry_params_for_update)
        sync_needed = @entry.saved_changes_affect_balances?

        # Handle tags separately - only when explicitly provided in the request
        # This allows clearing tags with tag_ids: [] while preserving tags when not specified
        if tags_provided?
          @entry.transaction.tag_ids = requested_tag_ids
          @entry.transaction.save!
          @entry.transaction.lock_attr!(:tag_ids) if @entry.transaction.tags.any?
        end

        @entry.sync_account_later if sync_needed
        @entry.lock_saved_attributes!
        @entry.mark_user_modified! if user_modified_requested?

        @transaction = @entry.transaction
        updated = true
        render :show
      else
        render json: {
          error: "validation_failed",
          message: "Transaction could not be updated",
          errors: @entry.errors.full_messages
        }, status: :unprocessable_entity
        raise ActiveRecord::Rollback
      end
    end

    # After the commit, so the enqueue runs here and not in a deferred
    # after-commit callback once the response is already rendered.
    @entry.apply_immediate_rules_later(changed_from: rule_input) if updated

  rescue => e
    Rails.logger.error "TransactionsController#update error: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")

    render json: {
      error: "internal_server_error",
      message: "An unexpected error occurred"
    }, status: :internal_server_error
  end

  def destroy
    if @entry.split_child?
      render json: { error: "validation_failed", message: "Split child transactions cannot be deleted individually." }, status: :unprocessable_entity
      return
    end

    # Checked again under the lock: a confirm landing since
    # ensure_write_permission changes them.
    changed_accounts = @entry.destroy_checking_transfer_removal! do |accounts|
      accounts.all? { |account| AccountPolicy.new(current_resource_owner, account).permits?(:write) }
    end
    @entry.sync_account_later
    changed_accounts.each { |account| account.sync_later }

    render json: {
      message: "Transaction deleted successfully"
    }, status: :ok

  rescue Entry::TransferRemovalNotPermittedError
    render_json({ error: "forbidden", message: "You do not have permission to delete this transaction" }, status: :forbidden)
  rescue Entry::SplitPartTransferredError
    render json: { error: "validation_failed", message: "A part of this split is linked as a transfer. Remove that transfer before you delete the transaction." }, status: :unprocessable_entity
  rescue => e
    Rails.logger.error "TransactionsController#destroy error: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")

    render json: {
      error: "internal_server_error",
      message: "An unexpected error occurred"
    }, status: :internal_server_error
  end

  private

    def set_transaction
      load_accessible_transaction(params[:id])
    end

    # Reading needs access to the account. Deleting, or changing anything
    # outside the annotate fields, needs the write tier (AccountPolicy#update?);
    # a member in the annotate tier may only change the AccountShare annotate
    # fields (notes, category, merchant, tags), the same split the web UI
    # applies in TransactionsController#permitted_entry_params. A refused request is a 403,
    # not a silently trimmed update, so the client learns nothing was applied.
    def ensure_write_permission
      level = action_name == "update" && annotate_only_update? ? :annotate : :write

      return unless require_api_account_permission!(@entry.account, level, resource: "transaction")
      return unless action_name == "destroy"

      # Deleting a transfer leg removes the transfer with its fees, and on a
      # counterpart that counts transfers the balance it moved.
      @entry.accounts_changed_by_transfer_removal.each do |account|
        return unless require_api_account_permission!(account, :write, resource: "transaction")
      end
    end

    # Judged on the permitted params, not raw params: keys outside
    # transaction_params are ignored on update for every role (account_id
    # included), so they cannot widen what an annotate-tier member changes.
    def annotate_only_update?
      transaction_params.except(
        *AccountShare::ANNOTATE_ENTRY_ATTRIBUTES, *AccountShare::ANNOTATE_TRANSACTION_ATTRIBUTES
      ).empty?
    end

    def ensure_read_scope
      authorize_scope!(:read)
    end

    def accessible_account_ids
      current_resource_owner.family.accounts
        .accessible_by(current_resource_owner)
        .where.not(status: "pending_deletion")
        .select(:id)
    end

    def accessible_transactions
      current_resource_owner.family.transactions
        .joins(:entry).where(entries: { account_id: accessible_account_ids })
    end

    # The rows the web budget category drill-down lists for this budget
    # (Budget#reportable_transactions), limited to accounts the caller can
    # access. A budget share does not share the owner's accounts, so without
    # that limit a viewer of a shared personal budget would get full details
    # of transactions on accounts nobody shared with them.
    def budget_transactions
      @budget.current_user = current_resource_owner
      @budget.reportable_transactions
        .where(entries: { account_id: accessible_account_ids })
    end

    def set_report_filters
      if params.key?(:budget_id)
        raise InvalidFilterError, "budget_id must be a valid UUID" unless valid_uuid?(params[:budget_id].to_s)

        # Same visibility as GET /api/v1/budgets/:id: the household budget,
        # the caller's own, or one its owner shared with the caller.
        @budget = current_resource_owner.family.budgets.find_by(id: params[:budget_id])
        raise ActiveRecord::RecordNotFound, "Budget not found" unless @budget&.viewable_by?(current_resource_owner)
      end

      @exclude_split_parents = boolean_filter_param(:exclude_split_parents)
      @excluded = boolean_filter_param(:excluded)
      @start_date = date_filter_param(:start_date)
      @end_date = date_filter_param(:end_date)
    end

    # Parsed before index runs so a malformed date is a 422, not a 500. This
    # filter has always accepted any format Date.parse reads, so it does not
    # use the strict ISO 8601 parse_date_param.
    def date_filter_param(key)
      return nil if params[key].blank?

      Date.parse(params[key].to_s)
    rescue Date::Error
      raise InvalidFilterError, "#{key} must be a valid date"
    end

    def apply_report_filters(query)
      # Same scope the web transactions list uses (Transaction::Search).
      query = query.merge(Entry.excluding_split_parents) if @exclude_split_parents
      query = query.where(entries: { excluded: @excluded }) unless @excluded.nil?
      query
    end

    def ensure_write_scope
      authorize_scope!(:write)
    end

    def apply_filters(query)
      # Account filtering
      if params[:account_id].present?
        query = query.where(entries: { account_id: params[:account_id] })
      end

      if params[:account_ids].present?
        account_ids = Array(params[:account_ids])
        query = query.where(entries: { account_id: account_ids })
      end

      # Category filtering
      if params[:category_id].present?
        query = query.where(category_id: params[:category_id])
      end

      if params[:category_ids].present?
        category_ids = Array(params[:category_ids])
        query = query.where(category_id: category_ids)
      end

      # Merchant filtering
      if params[:merchant_id].present?
        query = query.where(merchant_id: params[:merchant_id])
      end

      if params[:merchant_ids].present?
        merchant_ids = Array(params[:merchant_ids])
        query = query.where(merchant_id: merchant_ids)
      end

      # Date range filtering
      if @start_date
        query = query.where("entries.date >= ?", @start_date)
      end

      if @end_date
        query = query.where("entries.date <= ?", @end_date)
      end

      # Amount filtering
      if params[:min_amount].present?
        min_amount = params[:min_amount].to_f
        query = query.where("entries.amount >= ?", min_amount)
      end

      if params[:max_amount].present?
        max_amount = params[:max_amount].to_f
        query = query.where("entries.amount <= ?", max_amount)
      end

      # Tag filtering
      if params[:tag_ids].present?
        tag_ids = Array(params[:tag_ids])
        query = query.where(
          id: query.joins(:tags).where(tags: { id: tag_ids }).distinct.select(:id)
        )
      end

      # Transaction type filtering (income/expense)
      if params[:type].present?
        case params[:type].downcase
        when "income"
          query = query.where("entries.amount < 0")
        when "expense"
          query = query.where("entries.amount > 0")
        end
      end

      query
    end

    def apply_search(query)
      # Escape the caller's term so "%" and "_" match literally instead of
      # acting as ILIKE wildcards, where a bare "%" returns everything.
      search_term = "%#{ActiveRecord::Base.sanitize_sql_like(params[:search].to_s)}%"

      query
        .left_joins(:merchant)
        .where(
          "entries.name ILIKE ? OR entries.notes ILIKE ? OR merchants.name ILIKE ?",
          search_term, search_term, search_term
        )
    end

    def transaction_params
      params.require(:transaction).permit(
        :date, :amount, :name, :description, :notes, :currency,
        :category_id, :merchant_id, :nature, :user_modified, tag_ids: []
      )
    end

    # An API client can opt a transaction it creates or updates into the
    # same sync-protection a manual edit gets (Entry#protected_from_sync?) -
    # useful for a client that owns its own writes into an account also
    # linked to a bank-sync provider (Plaid/SimpleFin/etc.), so the next
    # sync only links its external_id to the entry instead of overwriting
    # the category/name the client already set.
    def user_modified_requested?
      ActiveModel::Type::Boolean.new.cast(transaction_params[:user_modified])
    end

    def account_id_param
      params.dig(:transaction, :account_id).presence
    end

    def entry_params_for_create
      entry_params = {
        name: transaction_params[:name] || transaction_params[:description],
        date: transaction_params[:date],
        amount: calculate_signed_amount,
        currency: transaction_params[:currency] || current_resource_owner.family.currency,
        notes: transaction_params[:notes],
        entryable_type: "Transaction",
        entryable_attributes: {
          category_id: transaction_params[:category_id],
          merchant_id: transaction_params[:merchant_id],
          tag_ids: requested_tag_ids
        }
      }
      if idempotency_key_requested?
        entry_params[:external_id] = idempotency_external_id
        entry_params[:source] = idempotency_source
      end

      entry_params.compact
    end

    def entry_params_for_update
      entry_params = {
        name: transaction_params[:name] || transaction_params[:description],
        date: transaction_params[:date],
        notes: transaction_params[:notes],
        entryable_attributes: {
          id: @entry.entryable_id,
          category_id: transaction_params[:category_id],
          merchant_id: transaction_params[:merchant_id]
          # Note: tag_ids handled separately in update action to distinguish
          # "not provided" from "explicitly set to empty"
        }.compact_blank
      }

      # A nature without an amount applies to the stored amount.
      if transaction_params[:amount].present?
        entry_params[:amount] = calculate_signed_amount
      elsif transaction_params[:nature].present?
        entry_params[:amount] = calculate_signed_amount(@entry.amount)
      end

      entry_params.compact
    end

    # Check if tag_ids was explicitly provided in the request.
    # This distinguishes between "user wants to update tags" vs "user didn't specify tags".
    def tags_provided?
      params[:transaction].key?(:tag_ids)
    end

    # Strong parameters drops a tag_ids of any other shape, which would read as
    # "no tags" and clear them on update.
    def malformed_tag_ids?
      tag_ids = params.require(:transaction)[:tag_ids]
      !(tag_ids.nil? || (tag_ids.is_a?(Array) && tag_ids.all?(String)))
    end

    # Tags belong to a family: ids are resolved through the caller's own, so
    # another family's tag is refused like one that does not exist.
    # An id that is not a UUID casts to nil and is unknown. It has to be refused
    # here: with only such ids the list is [nil], and the collection writer
    # would drop the nil and clear every tag.
    def unknown_tag_ids?
      ids = requested_tag_ids
      return true if ids.include?(nil)

      ids.any? && current_resource_owner.family.tags.where(id: ids).count != ids.size
    end

    # A client re-sends the ids it read back, so the category or merchant a
    # transaction already holds is not refused: no new link is made.
    def unknown_category_id?
      raw = transaction_params[:category_id].presence
      return false if raw.nil?

      id = canonical_uuid(raw)
      return true if id.nil?
      return false if id == @entry&.transaction&.category_id

      !current_resource_owner.family.categories.exists?(id: id)
    end

    # The family's own merchants, and provider merchants the caller can reach.
    # A family merchant on a reachable transaction isn't enough: it may be
    # another family's, linked before this check.
    def unknown_merchant_id?
      raw = transaction_params[:merchant_id].presence
      return false if raw.nil?

      id = canonical_uuid(raw)
      return true if id.nil?
      return false if id == @entry&.transaction&.merchant_id

      family = current_resource_owner.family
      !family.merchants.exists?(id: id) &&
        !family.available_merchants_for(current_resource_owner).where(type: "ProviderMerchant").exists?(id: id)
    end

    # The lowercase hyphenated form Postgres stores, so an id resent in another
    # case still matches the one a transaction holds. Nil for a non-UUID.
    def canonical_uuid(value)
      Category.type_for_attribute(:id).cast(value)
    end

    # The request's tag ids in canonical UUID form, each once. Postgres matches
    # a UUID in any case, so one tag spelled two ways is one tag, and writing
    # the raw list would store it twice.
    def requested_tag_ids
      @requested_tag_ids ||= Array(transaction_params[:tag_ids]).compact_blank
        .map { |id| Tag.type_for_attribute(:id).cast(id) }
        .uniq
    end

    def split_financial_fields_changed?
      params.dig(:transaction, :amount).present? ||
        params.dig(:transaction, :date).present? ||
        params.dig(:transaction, :nature).present?
    end

    def idempotency_key_requested?
      idempotency_external_id.present?
    end

    def idempotency_external_id
      idempotency_param_value(:external_id)
    end

    def idempotency_source
      idempotency_source_param.presence || "api"
    end

    def idempotency_source_param
      idempotency_param_value(:source)
    end

    def idempotency_param_value(key)
      value = params.dig(:transaction, key)
      value.to_s.presence if value.is_a?(String) || value.is_a?(Numeric)
    end

    def existing_idempotent_entry(account)
      account.entries.find_by(
        external_id: idempotency_external_id,
        source: idempotency_source
      )
    end

    def render_existing_idempotent_entry(entry)
      unless entry.entryable.is_a?(Transaction)
        render json: {
          error: "validation_failed",
          message: "External ID already exists for a non-transaction entry",
          errors: [ "External ID already exists for a non-transaction entry" ]
        }, status: :unprocessable_entity
        return
      end

      @entry = entry
      @transaction = entry.transaction
      render :show, status: :ok
    end

    def invalid_nature?
      nature = transaction_params[:nature]
      nature.present? && NATURES.exclude?(nature.to_s.downcase)
    end

    def transfer_amount_changed?
      amount = entry_params_for_update[:amount]
      amount.present? && amount.to_d != @entry.amount
    end

    def calculate_signed_amount(amount = transaction_params[:amount].to_f)
      nature = transaction_params[:nature]

      case nature.to_s.downcase
      when "income", "inflow"
        -amount.abs  # Income is negative
      when "expense", "outflow"
        amount.abs   # Expense is positive
      else
        amount       # Use as provided
      end
    end

    def safe_page_param
      page = params[:page].to_i
      page > 0 ? page : 1
    end

    def safe_per_page_param
      per_page = params[:per_page].to_i
      case per_page
      when 1..100
        per_page
      else
        25  # Default
      end
    end
end
