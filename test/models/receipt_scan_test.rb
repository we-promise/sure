require "test_helper"

class ReceiptScanTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @account = accounts(:depository)
  end

  test "receipts are read only when a photo can be: by a model that reads images, or through OCR" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    assert_not ReceiptScan.extraction_available?(family: @family, user: @user)

    use_ai_routes(extract_pdf: %w[openai/gpt-4.1-mini])
    assert ReceiptScan.extraction_available?(family: @family, user: @user)

    ocr = Ai::Config::Model.new(endpoint: Ai::Config::Endpoint.new(name: :ocr, protocol: :compatible, base_url: "http://ocr.local:8080/v1", location: :local),
                                name: "unlimited-ocr-2", capabilities: %i[ocr vision], ocr_prompt: "unlimited_ocr_2")
    text_model = AiTestHelper.test_config.models.find { _1.name == "qwen3-8b" }
    Ai::Config.with(AiTestHelper.build_ai_config([ text_model, ocr ], { extract_pdf: %w[gpu/qwen3-8b ocr/unlimited-ocr-2] })) do
      assert ReceiptScan.extraction_available?(family: @family, user: @user)
    end
  end

  test "receipts aren't read for a member who turned AI off" do
    use_ai_routes
    @user.update!(ai_enabled: false)

    assert_not ReceiptScan.extraction_available?(family: @family, user: @user)
  end

  test "deleting the transaction deletes its receipt and the receipt's files" do
    scan = upload
    blob = scan.file.blob
    assert blob.service.exist?(blob.key)

    purchase = scan.purchase

    perform_enqueued_jobs(only: ActiveStorage::PurgeJob) { scan.linked_transaction.entry.destroy! }

    assert_not ReceiptScan.exists?(scan.id)
    assert_not Purchase.exists?(purchase.id)
    assert_not ActiveStorage::Blob.exists?(blob.id)
    assert_not blob.service.exist?(blob.key)
  end

  test "deleting the family deletes its receipts and their purchases" do
    family = Family.create!(name: "Receipts Family")
    user = family.users.create!(email: "receipts-family@example.com", password: "Password1!", first_name: "R", last_name: "F")
    account = family.accounts.create!(owner: user, name: "Checking", balance: 0, currency: "USD", accountable: Depository.new)
    scan = ReceiptScan.create!(family:, user:, account:)
    purchase = scan.create_purchase!(family:, user:, source: :receipt)

    family.destroy!

    assert_not ReceiptScan.exists?(scan.id)
    assert_not Purchase.exists?(purchase.id)
  end

  test "a transaction keeps one receipt" do
    scan = upload
    other = ReceiptScan.create!(family: @family, user: @user, account: @account)

    assert_raises(ActiveRecord::RecordNotUnique) do
      other.create_purchase!(family: @family, user: @user, source: :receipt, linked_transaction: scan.linked_transaction)
    end
  end

  test "deleting the receipt's file from its transaction deletes the file" do
    scan = upload
    transaction = scan.linked_transaction
    attachment = transaction.attachments.first
    blob = attachment.blob
    assert blob.service.exist?(blob.key)

    transaction.purge_attachment(attachment)

    assert_not ActiveStorage::Blob.exists?(blob.id)
    assert_not blob.service.exist?(blob.key)
    assert_not scan.reload.file.attached?
  end

  test "a receipt whose file is still attached elsewhere leaves the file" do
    scan = upload
    other = Entry.create!(account: @account, name: "Other", date: Date.current, amount: 1, currency: "USD", entryable: Transaction.new)
    other.entryable.attachments.attach(scan.file.blob)
    blob_id = scan.file.blob_id
    bytes = scan.file.download
    scan.linked_transaction.attachments.find_by!(blob_id:).delete

    perform_enqueued_jobs(only: ActiveStorage::PurgeJob) { scan.destroy! }

    kept = other.entryable.reload.attachments.sole
    assert_equal blob_id, kept.blob_id
    assert_equal bytes, kept.download
  end

  test "account must belong to the family" do
    scan = ReceiptScan.new(family: families(:empty), user: @user, account: @account)

    assert_not scan.valid?
    assert scan.errors.of_kind?(:account, :invalid)
  end

  test "a scan outlives the member who uploaded it" do
    member = users(:family_member)
    scan = ReceiptScan.create!(family: @family, user: member, account: @account)

    member.destroy!

    assert_nil scan.reload.user
    assert_equal @account, scan.account
  end

  test "starts processing" do
    scan = ReceiptScan.create!(family: @family, user: @user, account: @account)

    assert scan.processing?
    assert_equal [], scan.review_reasons
  end

  test "flag! records the reason and marks the scan for review" do
    scan = receipt_scans(:processing)

    scan.flag!(:total_mismatch, expected: "10.00")

    assert scan.reload.needs_review?
    assert_equal [ { "reason" => "total_mismatch", "expected" => "10.00" } ], scan.review_reasons
  end

  test "destroying the account destroys its receipt scans" do
    scan = receipt_scans(:processing)

    scan.account.destroy!

    assert_not ReceiptScan.exists?(scan.id)
  end

  test "from_receipt? and receipt_processing? read the transaction's receipt scan" do
    transaction = transactions(:one)
    assert_not transaction.from_receipt?
    assert_not transaction.receipt_processing?

    attach_receipt(transaction, status: "processing")

    assert transaction.from_receipt?
    assert transaction.receipt_processing?
    assert_not Transaction.find(transaction.id).tap { attach_receipt(_1) }.receipt_processing?
  end

  test "a scan is matchable unless a reason it won't be matched on is flagged" do
    scan = upload

    assert scan.matchable?
    scan.flag!(:items_total_mismatch)
    assert scan.reload.matchable?
    scan.flag!(:missing_date)
    assert_not scan.reload.matchable?
  end

  private
    def upload
      use_ai_routes
      ReceiptScan.create_from_upload!(family: @family, user: @user, account: @account,
                                       uploads: [ Rack::Test::UploadedFile.new(file_fixture("receipts/rotated.jpg"), "image/jpeg") ])
    end
end
