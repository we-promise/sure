# frozen_string_literal: true

class Api::V1::ImportsController < Api::V1::BaseController
  include Pagy::Backend

  # Ensure proper scope authorization
  before_action :ensure_read_scope, only: [ :index, :show, :rows, :preflight ]
  before_action :ensure_write_scope, only: [ :create ]
  before_action :reject_guest_family_config_import!, only: [ :create ]
  before_action :set_import_with_rows, only: [ :show ]
  before_action :set_import, only: [ :rows ]
  before_action :set_search, only: [ :index ]
  # Read before create's catch-all rescue, so a bad flag is a 422 and no
  # import is created.
  before_action :set_publish, only: [ :create ]

  def index
    @pagy, @imports = pagy(
      @search.imports_scope.ordered,
      page: safe_page_param,
      limit: safe_per_page_param
    )

    @per_page = safe_per_page_param

    render :index

  rescue StandardError => e
    Rails.logger.error "ImportsController#index error: #{e.message}"
    render json: { error: "internal_server_error", message: "An unexpected error occurred." }, status: :internal_server_error
  end

  def show
    render :show
  rescue StandardError => e
    Rails.logger.error "ImportsController#show error: #{e.message}"
    render json: { error: "internal_server_error", message: "An unexpected error occurred." }, status: :internal_server_error
  end

  def rows
    @per_page = safe_per_page_param
    @pagy, @rows = pagy(
      @import.rows_ordered,
      page: safe_page_param,
      limit: @per_page
    )
    @rows.each(&:valid?)
    @row_mapping_lookup = readable_row_mappings.index_by { |mapping| [ mapping.type, mapping.key.to_s ] }

    render :rows
  rescue StandardError => e
    Rails.logger.error "ImportsController#rows error: #{e.message}"
    render json: { error: "internal_server_error", message: "An unexpected error occurred." }, status: :internal_server_error
  end

  def create
    family = current_resource_owner.family

    # 1. Determine type and validate
    type = params[:type].to_s.presence || "TransactionImport"
    unless Import::TYPES.include?(type)
      return render json: {
        error: "invalid_import_type",
        message: "type must be one of: #{Import.api_creatable_types.join(', ')}"
      }, status: :unprocessable_entity
    end

    # A Monarch import combines two exports and per-account choices, which
    # only the web import flow collects.
    unless type.constantize.api_creatable?
      return render json: {
        error: "unsupported_type",
        message: "Monarch imports need per-account choices that only the web app collects. Use the import flow in the web app."
      }, status: :unprocessable_entity
    end
    return create_sure_import(family) if type == "SureImport"

    # 2. Build the import object with permitted config attributes
    @import = family.imports.build(import_config_params.merge(type: type))

    # The target account must be one the API user can write to.
    if params[:account_id].present?
      account = visible_import_account
      unless account
        return render json: {
          error: "validation_failed",
          message: "Import could not be created",
          errors: [ "Account not found" ]
        }, status: :unprocessable_entity
      end
      return unless require_api_account_permission!(account)

      @import.account = account
    end

    # 3. Attach the uploaded file if present (with validation)
    if params[:file].present?
      file = params[:file]

      if file.size > Import.max_csv_size
        return render json: {
          error: "file_too_large",
          message: "File is too large. Maximum size is #{Import.max_csv_size / 1.megabyte}MB."
        }, status: :unprocessable_entity
      end

      unless Import::ALLOWED_CSV_MIME_TYPES.include?(file.content_type)
        return render json: {
          error: "invalid_file_type",
          message: "Invalid file type. Please upload a CSV file."
        }, status: :unprocessable_entity
      end

      @import.raw_file_str = file.read
    elsif params[:raw_file_content].present?
      if params[:raw_file_content].bytesize > Import.max_csv_size
        return render json: {
          error: "content_too_large",
          message: "Content is too large. Maximum size is #{Import.max_csv_size / 1.megabyte}MB."
        }, status: :unprocessable_entity
      end

      @import.raw_file_str = params[:raw_file_content]
    end

    # 4. Save and Process
    if @import.save
      # Generate rows if file content was provided
      if @import.uploaded?
        begin
          # All or nothing: rows kept without their mappings could still be
          # published from the web app, without categories or tags.
          Import.transaction do
            @import.generate_rows_from_csv
            @import.reload
            @import.sync_mappings
            @import.match_accounts_visible_to(current_resource_owner)
          end
        rescue StandardError => e
          Rails.logger.error "Row generation or mapping sync failed for import #{@import.id}: #{e.message}"
          message = "Import was uploaded but could not be processed."
          # The API returns `error` when the import is read, so it gets the same
          # general message and the exception's own text stays in the log.
          @import.reload.update!(status: :failed, error: message)
          render json: {
            error: "processing_failed",
            message: message,
            import_id: @import.id
          }, status: :internal_server_error
          return
        end
      end

      # If the import is configured (has rows), we can try to auto-publish or just leave it as pending
      # For API simplicity, if enough info is provided, we might want to trigger processing

      if @import.configured? && @publish
        if current_resource_owner.guest? && @import.creates_categories_or_tags?
          return render_json({ error: "forbidden", message: "Guests cannot create categories or tags", import_id: @import.id }, status: :forbidden)
        end

        if @import.mappings.accounts.exists?(mappable_id: nil) || !@import.mappings.all?(&:valid?)
          return render_json({
            error: "not_publishable",
            message: "Import was created but not published, because some of its values still need mapping. Finish it from the imports page in the web app.",
            import_id: @import.id
          }, status: :unprocessable_entity)
        end

        return unless publish_import
      end

      render :show, status: :created
    else
      render json: {
        error: "validation_failed",
        message: "Import could not be created",
        errors: @import.errors.full_messages
      }, status: :unprocessable_entity
    end

  rescue Import::MappingError => e
    render json: { error: "not_publishable", message: "Import was created but not published. #{e.message}", import_id: @import.id }, status: :unprocessable_entity
  rescue Import::EnqueueFailedError => e
    # The import and its rows are saved; publish_later restored the claim so a retry can queue it.
    # Return the id so the caller can resume instead of creating a duplicate.
    Rails.logger.error "ImportsController#create enqueue error: #{e.message}"
    render json: {
      error: "publish_failed",
      message: "Import was created but could not be queued for processing. The API can't publish an existing import: " \
               "publish it from the imports page in the web app (import_id identifies it) rather than creating it again.",
      import_id: @import&.id
    }, status: :internal_server_error
  rescue StandardError => e
    Rails.logger.error "ImportsController#create error: #{e.message}"
    render json: { error: "internal_server_error", message: "An unexpected error occurred." }, status: :internal_server_error
  end

  def preflight
    if params[:account_id].present?
      account = visible_import_account
      raise ActiveRecord::RecordNotFound unless account
      return unless require_api_account_permission!(account)
    end

    preflight_result = Import::Preflight.new(family: current_resource_owner.family, params: preflight_params).call
    render json: preflight_result.payload, status: preflight_result.status
  rescue ActiveRecord::RecordNotFound
    render json: {
      error: "record_not_found",
      message: "The requested resource was not found"
    }, status: :not_found
  rescue CSV::MalformedCSVError => e
    render json: {
      error: "invalid_csv",
      message: "CSV content could not be parsed",
      errors: [ e.message ]
    }, status: :unprocessable_entity
  rescue StandardError => e
    Rails.logger.error "ImportsController#preflight error: #{e.message}"
    e.backtrace&.each { |line| Rails.logger.error line }

    render json: {
      error: "internal_server_error",
      message: "Import preflight could not be completed."
    }, status: :internal_server_error
  end

  private

    def reject_guest_family_config_import!
      return true unless Import::FAMILY_CONFIG_TYPES.include?(params[:type].to_s)

      reject_guest_writes!
    end

    def set_import
      @import = import_scope.find(params[:id])
    rescue ActiveRecord::RecordNotFound
      render_import_not_found
    end

    # Account names in a file are matched against the whole family, so leave
    # out matches to accounts the API user can't see.
    def readable_row_mappings
      accounts = current_resource_owner.family.accounts.accessible_by(current_resource_owner)
      hidden = @import.mappings.accounts.where.not(mappable_id: nil).where.not(mappable_id: accounts.select(:id))

      @import.mappings.where.not(id: hidden.select(:id)).includes(:mappable)
    end

    def set_import_with_rows
      @import = import_scope.includes(:rows).find(params[:id])
    rescue ActiveRecord::RecordNotFound
      render_import_not_found
    end

    def set_search
      @search = Import::Search.new(import_scope, filters: {
        status: enum_filter_param(:status, Import.statuses.keys),
        type: enum_filter_param(:type, Import::TYPES)
      })
    end

    def set_publish
      @publish = boolean_filter_param(:publish)
    end

    def import_scope
      current_resource_owner.family.imports.viewable_by(current_resource_owner)
    end

    # The import is kept: only the publish is refused, as in the web.
    def render_import_busy
      render_json({ error: "import_busy", message: "The import is being changed or published right now. Try again in a moment.", import_id: @import.id }, status: :conflict)
    end

    def render_import_not_publishable(error)
      render_json({ error: "forbidden", message: error.api_message, import_id: @import.id }, status: :forbidden)
    end

    def render_import_not_found
      render json: { error: "not_found", message: "Import not found" }, status: :not_found
    end

    def ensure_write_scope
      authorize_scope!(:write)
    end

    def import_config_params
      params.permit(
        :date_col_label,
        :amount_col_label,
        :name_col_label,
        :category_col_label,
        :tags_col_label,
        :notes_col_label,
        :account_col_label,
        :qty_col_label,
        :ticker_col_label,
        :price_col_label,
        :entity_type_col_label,
        :currency_col_label,
        :exchange_operating_mic_col_label,
        :date_format,
        :number_format,
        :signage_convention,
        :col_sep,
        :amount_type_strategy,
        :amount_type_inflow_value,
        :rows_to_skip
      )
    end

    # The import's target account, when the API user can see it. Unknown,
    # malformed, cross-family and unshared ids all give nil, so the response
    # does not reveal which accounts exist; a visible account the user cannot
    # write to is then a 403, as in the rest of the API.
    def visible_import_account
      return unless valid_uuid?(params[:account_id])

      current_resource_owner.family.accounts
        .accessible_by(current_resource_owner)
        .find_by(id: params[:account_id])
    end

    def preflight_params
      params.permit(*Import::Preflight::PARAM_KEYS)
    end

    def create_sure_import(family)
      content, filename, content_type = sure_import_upload_attributes
      return unless content

      begin
        @import = persist_sure_import!(family, content, filename, content_type)
      rescue ActiveRecord::RecordInvalid => e
        render json: {
          error: "validation_failed",
          message: "Import could not be created",
          errors: e.record&.errors&.full_messages || @import&.errors&.full_messages || []
        }, status: :unprocessable_entity
        return
      rescue StandardError => e
        Rails.logger.error "Sure import creation failed: #{e.message}"
        render json: {
          error: "internal_server_error",
          message: "Import could not be created"
        }, status: :internal_server_error
        return
      end

      return if @publish && !publish_import

      render :show, status: :created
    end

    # Publishes @import for the API user. When it can't, renders why and
    # returns false; the import stays saved (failed when its file didn't
    # pass preflight, pending otherwise) and the response carries its id, so
    # a client fixes or republishes it instead of uploading it again.
    def publish_import
      @import.publish_later(user: current_resource_owner)
      true
    rescue Import::PublishNotAllowedError => e
      render_import_not_publishable(e)
      false
    rescue Import::PublishBusyError
      render_import_busy
      false
    rescue Import::AlreadyClaimedError
      # Another request claimed it first; its job publishes the import.
      render_json({ error: "already_publishing", message: "Another request is already publishing this import.", import_id: @import.id }, status: :conflict)
      false
    rescue Import::MaxRowCountExceededError
      render_publish_rejection("max_row_count_exceeded", "Import was uploaded but has too many rows to publish automatically.")
      false
    rescue SureImport::PreflightError
      render_publish_rejection("preflight_failed", "Import was uploaded but did not pass Sure NDJSON preflight.", errors: sure_import_error_lines)
      false
    rescue Import::EnqueueFailedError, Import::MappingError
      raise # #create answers them: how to finish the saved import, or why it can't be published
    rescue Import::NotPublishableError, Import::InvalidRowDataError => e
      # The exception's own message may describe internal state.
      Rails.logger.warn "Import not publishable for import #{@import.id}: #{e.message}"
      message = @import.is_a?(SureImport) ? "Import was uploaded but has no publishable records." : "Import was uploaded but has rows to fix before it can be published."
      render_publish_rejection("not_publishable", message)
      false
    rescue StandardError => e
      # Raised before the claim (publish_later releases its own claim when
      # the enqueue fails), so the import's status is not this request's.
      Rails.logger.error "Import publish failed for import #{@import.id}: #{e.message}"
      render json: { error: "publish_failed", message: "Import was uploaded but could not be queued for processing.", import_id: @import.id }, status: :internal_server_error
      false
    end

    def render_publish_rejection(error, message, **extra)
      render json: { error: error, message: message, **extra, import_id: @import.id }, status: :unprocessable_entity
    end

    def persist_sure_import!(family, content, filename, content_type)
      import = nil
      import = family.imports.create!(type: "SureImport")
      import.ndjson_file.attach(
        io: StringIO.new(content),
        filename: filename,
        content_type: content_type
      )
      import.sync_ndjson_rows_count!
      import
    rescue StandardError => e
      clean_up_failed_sure_import(import)
      raise
    end

    def sure_import_error_lines = @import.error.to_s.lines.map(&:strip).reject(&:blank?)

    def clean_up_failed_sure_import(import)
      return unless import

      begin
        import.ndjson_file.purge if import.ndjson_file.attached?
      rescue StandardError => e
        Rails.logger.warn "Failed to purge Sure import attachment #{import.id}: #{e.message}"
      ensure
        import.destroy if import.persisted?
      end
    end

    def sure_import_upload_attributes
      if params[:file].present?
        sure_import_file_upload_attributes(params[:file])
      elsif params[:raw_file_content].present?
        sure_import_raw_content_attributes(params[:raw_file_content].to_s)
      else
        render json: {
          error: "missing_content",
          message: "Provide a Sure NDJSON file or raw_file_content."
        }, status: :unprocessable_entity
        nil
      end
    end

    def sure_import_file_upload_attributes(file)
      if file.size > SureImport.max_ndjson_size
        render json: {
          error: "file_too_large",
          message: "File is too large. Maximum size is #{SureImport.max_ndjson_size / 1.megabyte}MB."
        }, status: :unprocessable_entity
        return
      end

      extension = File.extname(file.original_filename.to_s).downcase
      unless SureImport::ALLOWED_NDJSON_CONTENT_TYPES.include?(file.content_type) || extension.in?(%w[.ndjson .json])
        render json: {
          error: "invalid_file_type",
          message: "Invalid file type. Please upload a Sure NDJSON file."
        }, status: :unprocessable_entity
        return
      end

      content = file.read
      sure_import_validated_attributes(
        content: content,
        filename: file.original_filename.presence || "sure-import.ndjson",
        content_type: file.content_type.presence || "application/x-ndjson"
      )
    end

    def sure_import_raw_content_attributes(content)
      if content.bytesize > SureImport.max_ndjson_size
        render json: {
          error: "content_too_large",
          message: "Content is too large. Maximum size is #{SureImport.max_ndjson_size / 1.megabyte}MB."
        }, status: :unprocessable_entity
        return
      end

      sure_import_validated_attributes(
        content: content,
        filename: "sure-import.ndjson",
        content_type: "application/x-ndjson"
      )
    end

    def sure_import_validated_attributes(content:, filename:, content_type:)
      unless SureImport.valid_ndjson_first_line?(content)
        render json: {
          error: "invalid_ndjson",
          message: "Invalid Sure NDJSON content."
        }, status: :unprocessable_entity
        return
      end

      [ content, filename, content_type ]
    end
end
