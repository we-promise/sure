# frozen_string_literal: true

class Transaction::DiscardAttachmentJob < ApplicationJob
  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform(blob_id)
    # Active Storage destroys the row before deleting the bytes. Keep the
    # storage key available for another attempt if the service fails.
    ActiveStorage::Blob.transaction(requires_new: true) do
      ActiveStorage::Blob.find_by(id: blob_id)&.purge
    end
  end
end
