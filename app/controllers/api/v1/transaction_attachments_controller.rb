# frozen_string_literal: true

class Api::V1::TransactionAttachmentsController < Api::V1::BaseController
  include Api::V1::TransactionLookup

  api_key_area :transactions

  before_action -> { authorize_scope!(:write) }, only: [ :create, :destroy ]
  before_action -> { load_accessible_transaction(params[:transaction_id]) }

  def create
    return unless require_api_account_permission!(@entry.account, :annotate)

    attachments = Transaction::AttachmentUpload.new(@transaction).call(Array.wrap(params[:attachments]))
    render_json({ attachments: attachments.map { |attachment| metadata(attachment) } })
  rescue Transaction::AttachmentUpload::Invalid => e
    render_validation_error(e.message)
  rescue ActiveRecord::RecordInvalid
    render_validation_error("Could not attach files to this transaction")
  end

  def destroy
    return unless require_api_account_permission!(@entry.account, :write, resource: "attachment")

    attachment = @transaction.attachments.find_by(id: params[:id]) if valid_uuid?(params[:id])
    return render_json({ error: "not_found", message: "Attachment not found" }, status: :not_found) unless attachment

    @transaction.purge_attachment(attachment)
    head :no_content
  end

  private
    def metadata(attachment)
      { id: attachment.id, filename: attachment.filename.to_s,
        content_type: attachment.content_type, byte_size: attachment.byte_size }
    end
end
