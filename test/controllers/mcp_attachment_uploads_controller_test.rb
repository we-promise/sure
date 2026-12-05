require "test_helper"

class McpAttachmentUploadsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @upload = PendingTransactionAttachment.create!(user: users(:family_admin), family: users(:family_admin).family,
      filename: "receipt.pdf", expires_at: 1.hour.from_now)
  end

  test "stores an allowed upload and rejects reuse" do
    post transaction_attachment_upload_path(token: @upload.upload_id), params: "%PDF-1.4\n%%EOF",
      headers: { "CONTENT_TYPE" => "application/pdf" }

    assert_response :created
    assert @upload.reload.file.attached?
    assert_equal "receipt.pdf", @upload.file.filename.to_s

    post transaction_attachment_upload_path(token: @upload.upload_id), params: "%PDF-1.4\n%%EOF",
      headers: { "CONTENT_TYPE" => "application/pdf" }
    assert_response :not_found
  end

  test "rejects unknown, empty, oversized and unsupported uploads" do
    post transaction_attachment_upload_path(token: "missing"), params: "x"
    assert_response :not_found

    post transaction_attachment_upload_path(token: @upload.upload_id), params: ""
    assert_response :unprocessable_entity

    post transaction_attachment_upload_path(token: @upload.upload_id), params: "x" * (Transaction::MAX_ATTACHMENT_SIZE + 1)
    assert_response :payload_too_large

    post transaction_attachment_upload_path(token: @upload.upload_id), params: "plain text",
      headers: { "CONTENT_TYPE" => "text/plain" }
    assert_response :unsupported_media_type
  end

  test "rejects expired uploads" do
    @upload.update!(expires_at: 1.minute.ago)
    post transaction_attachment_upload_path(token: @upload.upload_id), params: "%PDF-1.4\n%%EOF"
    assert_response :not_found
  end
end
