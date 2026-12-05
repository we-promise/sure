class McpAttachmentUploadsController < ApplicationController
  skip_authentication
  skip_before_action :verify_authenticity_token
  skip_before_action :require_onboarding_and_upgrade
  MAX_BYTES = Transaction::MAX_ATTACHMENT_SIZE

  def create
    upload = PendingTransactionAttachment.find_by(upload_id: params[:token])
    return head :not_found unless upload
    return head :payload_too_large if request.content_length.to_i > MAX_BYTES

    bytes = request.body.read(MAX_BYTES + 1) || ""
    return head :payload_too_large if bytes.bytesize > MAX_BYTES
    return head :unprocessable_entity if bytes.empty?

    upload.with_lock do
      return head :not_found if upload.expired? || upload.file.attached?
      content_type = Marcel::MimeType.for(StringIO.new(bytes))
      return head :unsupported_media_type unless Transaction::ALLOWED_CONTENT_TYPES.include?(content_type)

      blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new(bytes), filename: upload.filename, content_type:, identify: true)
      upload.file.attach(blob)
    end
    head :created
  rescue ActiveStorage::InvariableError, ActiveRecord::RecordInvalid
    head :unprocessable_entity
  end
end
