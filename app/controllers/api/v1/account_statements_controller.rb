# frozen_string_literal: true

class Api::V1::AccountStatementsController < Api::V1::BaseController
  include Pagy::Backend

  before_action :ensure_read_scope, only: [ :index, :show ]
  before_action :ensure_write_scope, only: [ :create ]
  before_action :ensure_statement_manager
  before_action :set_statement, only: [ :show ]
  before_action :set_search, only: [ :index ]

  helper_method :accessible_account_ids

  def index
    statements = @search.account_statements_scope.includes(:account, :suggested_account).ordered
    @per_page = safe_per_page_param
    @pagy, @statements = pagy(statements, page: safe_page_param, limit: @per_page)

    render :index
  end

  def show
    render :show
  end

  def create
    file = params[:file]
    unless file.respond_to?(:read) && file.respond_to?(:original_filename)
      render_validation_error("file is required (multipart/form-data)")
      return
    end

    account = target_account
    return if performed?

    prepared_upload = AccountStatement.prepare_upload!(file)
    @statement = AccountStatement.create_from_prepared_upload!(
      family: family,
      account: account,
      prepared_upload: prepared_upload,
      uploader: current_resource_owner
    )

    if @statement.previously_new_record?
      render :show, status: :created
    else
      render_duplicate(@statement)
    end
  rescue AccountStatement::DuplicateUploadError => e
    render_duplicate(e.statement)
  rescue AccountStatement::InvalidUploadError
    render_validation_error(
      "file must be a readable #{AccountStatement::ACCEPTED_FILE_EXTENSIONS.join(", ")} document whose contents match its extension, " \
      "at most #{AccountStatement::MAX_FILE_SIZE / 1.megabyte} MB"
    )
  rescue ActiveRecord::RecordInvalid => e
    render json: {
      error: "validation_failed",
      message: "Statement could not be stored",
      errors: e.record.errors.full_messages
    }, status: :unprocessable_entity
  end

  private

    def family
      current_resource_owner.family
    end

    # Loaded once per request so rendering a page of statements checks each
    # suggested account without a query per row.
    def accessible_account_ids
      @accessible_account_ids ||= current_resource_owner.accessible_accounts.pluck(:id).to_set
    end

    def set_statement
      raise ActiveRecord::RecordNotFound unless valid_uuid?(params[:id])

      @statement = family.account_statements
        .includes(:account, :suggested_account)
        .find(params[:id])

      raise ActiveRecord::RecordNotFound unless @statement.viewable_by?(current_resource_owner)
    end

    # Uploading links the statement straight away, so it needs the same write
    # access to the account as the web upload form.
    def target_account
      account_id = params[:account_id].presence
      return nil if account_id.blank?

      account = family.accounts.writable_by(current_resource_owner).find_by(id: account_id) if valid_uuid?(account_id)
      return account if account

      render json: {
        error: "not_found",
        message: "No account you can write to matched account_id. Omit account_id to upload the statement unlinked."
      }, status: :not_found
      nil
    end

    # The existing copy may be filed against an account this user cannot see,
    # so its details are only returned when it is visible to them.
    def render_duplicate(statement)
      if statement.viewable_by?(current_resource_owner)
        @statement = statement
        @duplicate = true
        render :show, status: :ok
      else
        render json: {
          error: "duplicate",
          message: "This file is already in the Statement Vault"
        }, status: :conflict
      end
    end

    def set_search
      @search = AccountStatement::Search.new(family.account_statements.viewable_by(current_resource_owner), filters: {
        account_id: uuid_filter_param(:account_id),
        review_status: enum_filter_param(:review_status, AccountStatement.review_statuses.keys),
        content_sha256: string_filter_param(:content_sha256),
        start_date: date_filter_param(:start_date),
        end_date: date_filter_param(:end_date)
      })
    end

    def ensure_statement_manager
      return if AccountStatement.statement_manager?(current_resource_owner)

      render json: {
        error: "forbidden",
        message: "The Statement Vault requires an admin or member role"
      }, status: :forbidden
    end

    def ensure_write_scope
      authorize_scope!(:write)
    end
end
