# frozen_string_literal: true

require "test_helper"
require "support/transaction_attachment_cleanup_helper"

class Api::V1::TransactionAttachmentsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include TransactionAttachmentCleanupHelper

  setup do
    @transaction = transactions(:one)
    @url = api_v1_transaction_attachments_path(@transaction)
    @key = key_for(users(:family_admin))
  end

  test "uploads originals and returns only attachment metadata in request order" do
    post_files([ pdf, fixture_file_upload("profile_image.png", "image/png") ])
    assert_response :ok
    items = response.parsed_body.fetch("attachments")
    assert_equal [ "application/pdf", "image/png" ], items.pluck("content_type")
    attachment = @transaction.attachments.find(items.first.fetch("id"))
    assert_equal "%PDF-1.4\nreceipt", attachment.download
    assert_equal({ "id" => attachment.id, "filename" => "receipt.pdf", "content_type" => "application/pdf",
                   "byte_size" => attachment.download.bytesize }, items.first)
  end

  test "detects JPEG, GIF and WebP from bytes without trusting client labels" do
    files = [ "\xFF\xD8\xFF\xE0".b, "GIF89a", "RIFF\x20\x00\x00\x00WEBPVP8 " ].map do |bytes|
      Rack::Test::UploadedFile.new(StringIO.new(bytes), "application/octet-stream", true, original_filename: "photo")
    end
    post_files(files)
    assert_response :ok
    assert_equal %w[image/jpeg image/gif image/webp], response.parsed_body.fetch("attachments").pluck("content_type")
  end

  test "rolls back stored bytes and rows when a batch fails before commit" do
    service = ActiveStorage::Blob.service
    stored_keys = []
    depth = Transaction.connection.open_transactions
    service.expects(:upload).twice.with do |key, *_|
      assert_equal depth, Transaction.connection.open_transactions
      assert ActiveStorage::Blob.exists?(key: key), "Reserve the blob key before writing bytes"
      stored_keys << key
      true
    end.returns(nil).then.raises(ActiveStorage::IntegrityError)
    service.expects(:delete).twice.with { |key| stored_keys.delete(key) }

    assert_no_difference("ActiveStorage::Blob.count") do
      assert_raises(ActiveStorage::IntegrityError) { post_files([ pdf, pdf("other") ]) }
    end
    assert_empty stored_keys
    assert_empty @transaction.attachments
  end

  test "a failed cleanup does not hide the upload error or stop other purges" do
    service = ActiveStorage::Blob.service
    service.expects(:upload).twice.returns(nil).then.raises(ActiveStorage::IntegrityError)
    service.expects(:delete).times(3).raises(IOError).then.returns(nil).then.returns(nil)

    existing = ActiveStorage::Blob.pluck(:id)
    assert_enqueued_with(job: Transaction::DiscardAttachmentJob) do
      assert_raises(ActiveStorage::IntegrityError) { post_files([ pdf, pdf("other") ]) }
    end
    failed = ActiveStorage::Blob.where.not(id: existing).sole
    perform_enqueued_jobs only: Transaction::DiscardAttachmentJob
    assert_not ActiveStorage::Blob.exists?(failed.id)
    assert_empty @transaction.attachments
  end

  test "discards the staged copy when another request attaches the same bytes during upload" do
    bytes = "%PDF-1.4\nreceipt"
    winner = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(bytes), filename: "first.pdf", content_type: "application/pdf",
      metadata: { "sha256" => Digest::SHA256.hexdigest(bytes) }
    )
    service = ActiveStorage::Blob.service
    service.expects(:upload).with do |key, *_|
      @transaction.attachments.attach(winner)
      key != winner.key
    end
    service.expects(:delete).with { |key| key != winner.key }

    assert_no_difference("ActiveStorage::Blob.count") { post_files([ pdf ]) }
    assert_response :ok
    assert_equal [ winner.id ], @transaction.attachments.pluck(:blob_id)
    assert_equal [ "first.pdf" ], response.parsed_body.fetch("attachments").pluck("filename")
  end

  test "legacy files without a digest stay separate from retryable uploads" do
    @transaction.attachments.attach(io: StringIO.new("%PDF-1.4\nreceipt"), filename: "legacy.pdf", content_type: "application/pdf")
    assert_difference("@transaction.attachments.count", 1) do
      2.times do
        post_files([ pdf ])
        assert_response :ok
      end
    end
  end

  test "queues the purge only after the transaction commits" do
    post_files([ pdf ])
    attachment = @transaction.attachments.first
    assert_enqueued_with(job: Transaction::DiscardAttachmentJob, args: [ attachment.blob_id ]) do
      Transaction.transaction(requires_new: true) do
        assert_no_enqueued_jobs only: Transaction::DiscardAttachmentJob do
          @transaction.purge_attachment(attachment)
        end
      end
    end
  end

  test "a later web copy does not change the attachment returned on API retry" do
    post_files([ pdf ])
    assert_response :ok
    original = response.parsed_body.fetch("attachments")

    sign_in users(:family_admin)
    travel 1.second do
      post transaction_attachments_path(@transaction), params: { attachment: pdf("receipt", "web.pdf") }
      assert_redirected_to transaction_path(@transaction.entry)
    end
    assert_equal 2, @transaction.attachments.count

    post_files([ pdf ])
    assert_response :ok
    assert_equal original, response.parsed_body.fetch("attachments")
    assert_equal 2, @transaction.attachments.count
  end

  test "retries reuse the attachment even when renamed or mixed with new files" do
    post_files([ pdf ])
    assert_response :ok
    original = response.parsed_body.fetch("attachments").first
    assert_difference("ActiveStorage::Blob.count", 1) do
      post_files([ pdf("new"), pdf("receipt", "renamed.pdf"), pdf("new") ])
    end
    assert_response :ok
    items = response.parsed_body.fetch("attachments")
    assert_equal 2, items.size
    assert_equal original, items.last
    assert_equal 2, @transaction.attachments.count
  end

  test "counts distinct files but bounds raw multipart work" do
    post_files(10.times.map { |i| pdf(i.to_s) } + [ pdf("0") ])
    assert_response :ok
    assert_equal 10, response.parsed_body.fetch("attachments").size
    assert_equal 10, @transaction.attachments.count

    post_files(Array.new(20) { pdf("0") })
    assert_response :ok
    assert_equal 1, response.parsed_body.fetch("attachments").size

    Marcel::MimeType.expects(:for).never
    post_files(Array.new(21) { pdf("0") })
    assert_response :unprocessable_entity
    assert_match "20 files per request", response.parsed_body.fetch("message")
  end

  test "checks capacity after matching retries and never partially attaches" do
    post_files(10.times.map { |i| pdf(i.to_s) })
    assert_response :ok
    original = response.parsed_body.fetch("attachments").first
    post_files([ pdf("0") ])
    assert_response :ok
    assert_equal [ original ], response.parsed_body.fetch("attachments")
    assert_no_difference("ActiveStorage::Blob.count") do
      post_files([ pdf("0"), pdf("extra") ])
      assert_response :unprocessable_entity
    end
    assert_equal 10, @transaction.attachments.count
  end

  test "rejects missing, forged, empty, oversized and unsupported parts without storing the good file" do
    empty = Rack::Test::UploadedFile.new(StringIO.new(""), "application/pdf", true, original_filename: "empty.pdf")
    assert_no_difference("ActiveStorage::Blob.count") do
      [ [], [ "signed-blob-id" ], [ pdf, empty ], [ pdf, fixture_file_upload("test.txt", "image/png") ],
        [ pdf("a" * Transaction::MAX_ATTACHMENT_SIZE) ] ].each do |files|
        post_files(files)
        assert_response :unprocessable_entity
        assert_equal "validation_failed", response.parsed_body.fetch("error")
      end
    end
    assert_empty @transaction.attachments
  end

  test "retries receipt cleanup after a storage failure" do
    assert_receipt_cleanup_retries(@transaction) do |attachment|
      delete "#{@url}/#{attachment.id}", headers: api_headers(@key)
      assert_response :no_content
    end
  end

  test "cleanup preserves a receipt attached to another transaction" do
    post_files([ pdf ])
    attachment = @transaction.attachments.first
    blob = attachment.blob
    other = entries(:transfer_out).entryable
    other.attachments.attach(blob)

    delete "#{@url}/#{attachment.id}", headers: api_headers(@key)
    assert_response :no_content
    perform_enqueued_jobs only: Transaction::DiscardAttachmentJob
    assert_performed_with(job: Transaction::DiscardAttachmentJob, args: [ blob.id ])

    assert_empty @transaction.reload.attachments
    assert_equal "%PDF-1.4\nreceipt", other.reload.attachments.find_by!(blob: blob).download
  end

  test "deletes only the requested attachment and returns not found on a second delete" do
    post_files([ pdf, pdf("other") ])
    attachment = @transaction.attachments.first
    assert_difference("@transaction.attachments.count", -1) do
      delete "#{@url}/#{attachment.id}", headers: api_headers(@key)
      assert_response :no_content
    end
    delete "#{@url}/#{attachment.id}", headers: api_headers(@key)
    assert_response :not_found
  end

  test "cannot delete another transaction's attachment or use a malformed id" do
    post_files([ pdf ])
    id = @transaction.attachments.first.id
    other = entries(:transfer_out).entryable
    delete api_v1_transaction_attachment_path(other, id), headers: api_headers(@key)
    assert_response :not_found
    delete "#{@url}/invalid", headers: api_headers(@key)
    assert_response :not_found
    assert @transaction.attachments.exists?(id)
  end

  test "both actions require authentication and read_write scope" do
    assert_writes_denied({}, :unauthorized)
    @key.destroy!
    assert_writes_denied(api_headers(key_for(users(:family_admin), "read")), :forbidden)
  end

  test "hides inaccessible transactions and refuses writes to read-only accounts" do
    assert_writes_denied(api_headers(key_for(users(:empty))), :not_found)
    headers = api_headers(key_for(users(:family_member)))
    share = account_shares(:depository_shared_with_member)
    share.update!(permission: "read_only")
    assert_writes_denied(headers, :forbidden)
    share.destroy!
    assert_writes_denied(headers, :not_found)
  end

  test "read_write shares can upload but only full control can also delete" do
    share = account_shares(:depository_shared_with_member)
    share.update!(permission: "read_write")
    @key = key_for(users(:family_member))
    post_files([ pdf ])
    assert_response :ok
    path = "#{@url}/#{@transaction.attachments.first.id}"
    delete path, headers: api_headers(@key)
    assert_response :forbidden
    share.update!(permission: "full_control")
    delete path, headers: api_headers(@key)
    assert_response :no_content
  end

  private
    def post_files(files)
      post @url, params: { attachments: files }, headers: api_headers(@key)
    end

    def assert_writes_denied(headers, status)
      post @url, params: { attachments: [ pdf ] }, headers: headers
      assert_response status
      delete "#{@url}/#{SecureRandom.uuid}", headers: headers
      assert_response status
      assert_empty @transaction.attachments
    end

    def pdf(content = "receipt", name = "receipt.pdf")
      Rack::Test::UploadedFile.new(StringIO.new("%PDF-1.4\n#{content}"), "application/pdf", true, original_filename: name)
    end

    def key_for(user, scope = "read_write")
      user.api_keys.active.destroy_all
      ApiKey.create!(user: user, name: "Attachment key", scopes: [ scope ], display_key: "test_#{SecureRandom.hex(8)}")
    end

    def api_headers(api_key)
      { "X-Api-Key" => api_key.display_key }
    end
end
