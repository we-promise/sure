module TransactionAttachmentCleanupHelper
  def assert_receipt_cleanup_retries(transaction)
    blob = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new("%PDF-1.4\nreceipt"), filename: "receipt.pdf", content_type: "application/pdf"
    )
    transaction.attachments.attach(blob)
    service = blob.service
    service.expects(:delete).with(blob.key).once.raises(IOError)

    yield transaction.attachments.find_by!(blob: blob)
    assert_empty transaction.reload.attachments
    assert_no_enqueued_jobs only: ActiveStorage::PurgeJob
    perform_enqueued_jobs only: Transaction::DiscardAttachmentJob

    assert_equal blob.key, ActiveStorage::Blob.find(blob.id).key
    assert service.exist?(blob.key)
    assert_enqueued_with(job: Transaction::DiscardAttachmentJob, args: [ blob.id ])

    service.unstub(:delete)
    perform_enqueued_jobs only: Transaction::DiscardAttachmentJob
    refute service.exist?(blob.key)
    refute ActiveStorage::Blob.exists?(blob.id)

    Transaction::DiscardAttachmentJob.perform_now(blob.id)
    assert_no_enqueued_jobs only: Transaction::DiscardAttachmentJob
  end
end
