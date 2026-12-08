# frozen_string_literal: true

class Api::V1::ReceiptsController < Api::V1::BaseController
  before_action :ensure_read_scope, only: [ :show ]
  before_action :ensure_write_scope, only: [ :create ]

  def create
    # Receipt scanning is a preview feature, on the API as on the web; scans stay readable
    # after a user turns preview features off.
    unless current_resource_owner.preview_features_enabled?
      return render_json({ error: "preview_required", message: "Receipt scanning is a preview feature. Turn on preview features to use it." }, status: :forbidden)
    end

    client_upload_id = params[:client_upload_id].presence
    if client_upload_id && !valid_uuid?(client_upload_id)
      return render_validation_error("client_upload_id must be a UUID")
    end
    # Stored lowercase, so a retry that changes the letter case still finds the first upload.
    client_upload_id = client_upload_id&.downcase
    # A retry of an upload that already went through (the response was lost, or the client gave
    # up waiting) gets the scan it made, not a second one, even if reading has become unavailable
    # since: a retry reads nothing.
    return render_retried_upload(client_upload_id) if client_upload_id && current_resource_owner.receipt_scans.exists?(client_upload_id:)

    unless ReceiptScan.extraction_available?(family: family, user: current_resource_owner)
      return render_json({ error: "ai_unavailable", message: "Receipt scanning is not available on this instance." }, status: :forbidden)
    end

    account = target_account
    return if performed?

    @scan = ReceiptScan.create_from_upload!(
      family: family,
      user: current_resource_owner,
      account: account,
      uploads: Array(params[:files]),
      client_upload_id: client_upload_id
    )

    render :show, status: :accepted
  rescue ReceiptScan::InvalidUpload => e
    render_validation_error(e.message)
  rescue ActiveRecord::RecordNotUnique
    # The same upload's first request committed while this one was storing its files.
    raise unless client_upload_id && current_resource_owner.receipt_scans.exists?(client_upload_id:)

    render_retried_upload(client_upload_id)
  end

  def show
    @scan = family.receipt_scans
      .where(account_id: current_resource_owner.accessible_accounts.visible.select(:id))
      .find_by(id: params[:id]) if valid_uuid?(params[:id])

    return render_json({ error: "not_found", message: "Receipt not found" }, status: :not_found) unless @scan

    render :show
  end

  private
    # The scan this user's earlier request with the same client_upload_id made, under the rule
    # `show` reads scans by. One the user can no longer see (the account was unshared, deleted or
    # moved) is a conflict rather than a second upload under the same id.
    def render_retried_upload(client_upload_id)
      @scan = family.receipt_scans
        .where(user: current_resource_owner, account_id: current_resource_owner.accessible_accounts.visible.select(:id))
        .find_by(client_upload_id:)
      return render :show, status: :ok if @scan

      render_json({ error: "conflict", message: "client_upload_id belongs to an upload you can no longer see." }, status: :conflict)
    end

    def ensure_write_scope
      authorize_scope!(:write)
    end

    def family
      current_resource_owner.family
    end

    def target_account
      account_id = params[:account_id].presence
      account = family.accounts.writable_by(current_resource_owner).visible.find_by(id: account_id) if valid_uuid?(account_id)
      return account if account

      render_json({ error: "not_found", message: "No account you can write to matched account_id." }, status: :not_found)
      nil
    end
end
