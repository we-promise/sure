class PurgePendingTransactionAttachmentJob < ApplicationJob
  queue_as :default

  def perform(upload)
    return unless upload.expired?
    upload.file.purge if upload.file.attached?
    upload.destroy!
  end
end
