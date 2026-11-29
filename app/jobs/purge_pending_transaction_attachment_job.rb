class PurgePendingTransactionAttachmentJob < ApplicationJob
  queue_as :default

  def perform(upload)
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
  end
end
