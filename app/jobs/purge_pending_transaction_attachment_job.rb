class PurgePendingTransactionAttachmentJob < ApplicationJob
  queue_as :default

  def perform(upload_id)
    upload = PendingTransactionAttachment.find_by(id: upload_id)
    return unless upload

    upload.with_lock do
      return unless upload.expired?

      if upload.file.attached?
        attachment = upload.file.attachment
        blob = attachment.blob
        blob.service.delete(blob.key)
        attachment.destroy!
        blob.destroy!
      end

      upload.destroy!
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end
end
