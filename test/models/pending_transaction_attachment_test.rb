require "test_helper"

class PendingTransactionAttachmentTest < ActiveSupport::TestCase
  test "generates a unique upload id and requires the upload metadata" do
    attributes = { user: users(:family_admin), family: users(:family_admin).family,
      filename: "receipt.pdf", expires_at: 1.hour.from_now }
    first = PendingTransactionAttachment.create!(attributes)
    second = PendingTransactionAttachment.create!(attributes)

    assert first.upload_id.present?
    refute_equal first.upload_id, second.upload_id
    assert_raises(ActiveRecord::RecordInvalid) do
      PendingTransactionAttachment.create!(attributes.merge(filename: nil))
    end
  end

  test "reports expiration against the current time" do
    upload = PendingTransactionAttachment.new(expires_at: 1.minute.from_now)
    refute upload.expired?
    upload.expires_at = 1.minute.ago
    assert upload.expired?
  end
end
