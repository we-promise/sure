require "test_helper"

class ActiveStorageAuthorizationTest < ActionDispatch::IntegrationTest
  setup do
    @user_a = users(:family_admin) # In dylan_family
    @user_b = users(:empty) # In empty family

    @transaction_a = transactions(:one) # Assuming it belongs to dylan_family via its entry/account
    @transaction_a.attachments.attach(
      io: StringIO.new("Family A Secret Receipt"),
      filename: "receipt.pdf",
      content_type: "application/pdf"
    )
    @attachment_a = @transaction_a.attachments.first

    @statement_a = AccountStatement.create_from_upload!(
      family: @user_a.family,
      account: @transaction_a.entry.account,
      file: uploaded_file(
        filename: "statement.pdf",
        content_type: "application/pdf",
        content: "%PDF-1.4 Family A Secret Statement"
      )
    )
  end

  test "user can access attachments within their own family" do
    sign_in @user_a

    # Get the redirect URL from our controller
    get transaction_attachment_path(@transaction_a, @attachment_a)
    assert_response :redirect

    # Follow the redirect to ActiveStorage::Blobs::RedirectController
    follow_redirect!

    # In test/local environment, it will redirect again to a disk URL
    assert_response :redirect
    assert_match(/rails\/active_storage\/disk/, response.header["Location"])
  end

  test "disk service urls require authentication" do
    sign_in @user_a

    get rails_blob_path(@statement_a.original_file)
    assert_response :redirect
    disk_url = response.location
    sign_out @user_a

    get disk_url

    assert_redirected_to new_session_url
  end

  test "a disk service url lets the browser keep an account logo for as long as the url is valid" do
    sign_in @user_a
    account = @user_a.family.accounts.first
    account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "logo.png", content_type: "image/png")

    get rails_blob_path(account.logo)
    get response.location

    assert_response :success
    cache_control = response.headers["Cache-Control"]
    assert_includes cache_control, "max-age=#{ActiveStorage.service_urls_expire_in.to_i}"
    assert_includes cache_control, "private"
    assert_includes cache_control, "immutable"
  end

  # A cached response would be served without the authorization checks.
  test "a disk service url for a protected file still has the browser ask every time" do
    sign_in @user_a

    get rails_blob_path(@statement_a.original_file)
    get response.location

    assert_response :success
    cache_control = response.headers["Cache-Control"]
    assert_not_includes cache_control, "immutable"
    assert_includes cache_control, "must-revalidate"
  end

  test "disk service urls enforce statement blob authorization" do
    sign_in @user_a

    get rails_blob_path(@statement_a.original_file)
    assert_response :redirect
    disk_url = response.location
    sign_out @user_a
    sign_in @user_b

    get disk_url

    assert_response :not_found
  end

  test "user cannot access attachments from a different family" do
    sign_in @user_b

    # Even if they find the signed global ID (which is hard but possible),
    # the monkey patch should block them at the blob controller level.
    # We bypass our controller and go straight to the blob serving URL to test the security layer
    get rails_blob_path(@attachment_a)

    # The monkey patch raises ActiveRecord::RecordNotFound which rails converts to 404
    assert_response :not_found
  end

  test "user cannot access variants from a different family" do
    # Attach an image to test variants
    file = File.open(Rails.root.join("test/fixtures/files/square-placeholder.png"))
    @transaction_a.attachments.attach(io: file, filename: "test.png", content_type: "image/png")
    attachment = @transaction_a.attachments.last
    variant = attachment.variant(resize_to_limit: [ 100, 100 ]).processed

    sign_in @user_b

    # Straight to the representation URL
    get rails_representation_path(variant)

    assert_response :not_found
  end

  test "user cannot access statement blob from a different family" do
    sign_in @user_b

    get rails_blob_path(@statement_a.original_file)

    assert_response :not_found
  end

  test "unauthenticated user is redirected before statement blob access" do
    get rails_blob_path(@statement_a.original_file)

    assert_redirected_to new_session_url
  end

  test "user cannot access linked statement blob for an inaccessible account" do
    private_account = accounts(:other_asset)
    statement = AccountStatement.create_from_upload!(
      family: @user_a.family,
      account: private_account,
      file: uploaded_file(
        filename: "private_statement.pdf",
        content_type: "application/pdf",
        content: "%PDF-1.4 Private Family Statement"
      )
    )

    sign_in users(:family_member)

    get rails_blob_path(statement.original_file)

    assert_response :not_found
  end

  test "user can access linked statement blob for a shared account" do
    statement = AccountStatement.create_from_upload!(
      family: @user_a.family,
      account: accounts(:credit_card),
      file: uploaded_file(
        filename: "shared_statement.pdf",
        content_type: "application/pdf",
        content: "%PDF-1.4 Shared Family Statement"
      )
    )

    sign_in users(:family_member)

    get rails_blob_path(statement.original_file)

    assert_response :redirect
    follow_redirect!
    assert_response :success
    assert_match(/rails\/active_storage\/disk/, request.path)
  end

  test "guest cannot access unmatched statement blob" do
    statement = AccountStatement.create_from_upload!(
      family: @user_a.family,
      account: nil,
      file: uploaded_file(
        filename: "unmatched_statement.pdf",
        content_type: "application/pdf",
        content: "%PDF-1.4 Unmatched Family Statement"
      )
    )

    sign_in family_guest

    get rails_blob_path(statement.original_file)

    assert_response :not_found
  end

  test "orphaned statement attachment fails closed" do
    attachment = @statement_a.original_file.attachment
    attachment.update_columns(record_id: SecureRandom.uuid)

    sign_in @user_a

    get rails_blob_path(attachment)

    assert_response :not_found
  end

  test "unattached blobs fail closed" do
    blob = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new("unattached statement"),
      filename: "unattached.csv",
      content_type: "text/csv"
    )

    sign_in @user_a

    get rails_blob_path(blob)

    assert_response :not_found
  end

  test "blob authorization checks protected attachments even when blob is also attached elsewhere" do
    document = FamilyDocument.create!(family: @user_a.family, filename: "shared.pdf", status: "ready")
    document.file.attach(@statement_a.original_file.blob)

    sign_in @user_b

    get rails_blob_path(document.file)

    assert_response :not_found
  end

  test "blob authorization denies when any protected attachment is unauthorized" do
    statement_b = AccountStatement.new(
      family: @user_b.family,
      filename: "shared_statement.pdf",
      content_type: @statement_a.content_type,
      byte_size: @statement_a.byte_size,
      checksum: @statement_a.checksum,
      content_sha256: @statement_a.content_sha256,
      currency: @user_b.family.currency
    )
    statement_b.original_file.attach(@statement_a.original_file.blob)
    statement_b.save!

    sign_in @user_a

    get rails_blob_path(@statement_a.original_file)

    assert_response :not_found
  end

  test "unknown protected attachment types fail closed" do
    blob = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new("unknown protected attachment"),
      filename: "unknown.csv",
      content_type: "text/csv"
    )
    ActiveStorage::Attachment.insert!(
      {
      name: "file",
      record_type: "ProtectedAttachmentProbe",
      record_id: SecureRandom.uuid,
      blob_id: blob.id,
      created_at: Time.current
      }
    )

    with_protected_record_types("Transaction", "AccountStatement", "ProtectedAttachmentProbe") do
      sign_in @user_a

      get rails_blob_path(blob)

      assert_response :not_found
    end
  end

  test "direct uploads require authentication" do
    post rails_direct_uploads_path, params: {
      blob: {
        filename: "statement.csv",
        byte_size: 1,
        checksum: Digest::MD5.base64digest("1"),
        content_type: "text/csv"
      }
    }, as: :json

    assert_redirected_to new_session_url
  end

  test "authenticated direct uploads can create unattached blobs" do
    sign_in @user_a

    post rails_direct_uploads_path, params: {
      blob: {
        filename: "statement.csv",
        byte_size: 1,
        checksum: Digest::MD5.base64digest("1"),
        content_type: "text/csv"
      }
    }, as: :json

    assert_response :success
    assert response.parsed_body["signed_id"].present?
  end

  test "orphaned transaction attachment fails closed" do
    @attachment_a.update_columns(record_id: SecureRandom.uuid)

    sign_in @user_a

    get rails_blob_path(@attachment_a)

    assert_response :not_found
  end

  test "family admin can access their own family export" do
    export = attach_family_export(@user_a.family)

    sign_in @user_a

    get rails_blob_path(export.export_file)

    assert_response :redirect
    follow_redirect!
    assert_response :success
  end

  test "user cannot access family export from a different family" do
    export = attach_family_export(@user_a.family)

    sign_in @user_b

    get rails_blob_path(export.export_file)

    assert_response :not_found
  end

  test "non-admin family member cannot access family export" do
    export = attach_family_export(@user_a.family)

    sign_in users(:family_member)

    get rails_blob_path(export.export_file)

    assert_response :not_found
  end

  test "user can access pdf import file within their own family" do
    import = imports(:pdf)
    import.pdf_file.attach(io: StringIO.new("%PDF-1.4 Family A Import"), filename: "import.pdf", content_type: "application/pdf")

    sign_in @user_a

    get rails_blob_path(import.pdf_file)

    assert_response :redirect
    follow_redirect!
    assert_response :success
  end

  test "user cannot access pdf import file from a different family" do
    import = imports(:pdf)
    import.pdf_file.attach(io: StringIO.new("%PDF-1.4 Family A Import"), filename: "import.pdf", content_type: "application/pdf")

    sign_in @user_b

    get rails_blob_path(import.pdf_file)

    assert_response :not_found
  end

  test "user cannot access pdf import file linked to a statement they cannot view" do
    statement = AccountStatement.create_from_upload!(
      family: @user_a.family,
      account: accounts(:other_asset),
      file: uploaded_file(
        filename: "private_import_statement.pdf",
        content_type: "application/pdf",
        content: "%PDF-1.4 Private Import Statement"
      )
    )
    import = imports(:pdf)
    import.update!(account_statement: statement)
    import.pdf_file.attach(io: StringIO.new("%PDF-1.4 Private Import"), filename: "import.pdf", content_type: "application/pdf")

    sign_in users(:family_member)

    get rails_blob_path(import.pdf_file)

    assert_response :not_found
  end

  test "user can access pdf import file linked to a statement they can view" do
    statement = AccountStatement.create_from_upload!(
      family: @user_a.family,
      account: accounts(:depository),
      file: uploaded_file(
        filename: "viewable_import_statement.pdf",
        content_type: "application/pdf",
        content: "%PDF-1.4 Viewable Import Statement"
      )
    )
    import = imports(:pdf)
    import.update!(account_statement: statement)
    import.pdf_file.attach(io: StringIO.new("%PDF-1.4 Viewable Import"), filename: "import.pdf", content_type: "application/pdf")

    sign_in @user_a

    get rails_blob_path(import.pdf_file)

    assert_response :redirect
    follow_redirect!
    assert_response :success
  end

  test "member can access pdf import file linked to a statement on an account shared with them" do
    statement = AccountStatement.create_from_upload!(
      family: @user_a.family,
      account: accounts(:credit_card),
      file: uploaded_file(
        filename: "shared_import_statement.pdf",
        content_type: "application/pdf",
        content: "%PDF-1.4 Shared Import Statement"
      )
    )
    import = imports(:pdf)
    import.update!(account_statement: statement)
    import.pdf_file.attach(io: StringIO.new("%PDF-1.4 Shared Import"), filename: "import.pdf", content_type: "application/pdf")

    sign_in users(:family_member)

    get rails_blob_path(import.pdf_file)

    assert_response :redirect
    follow_redirect!
    assert_response :success
  end

  test "user cannot access sure import file from a different family" do
    import = SureImport.create!(family: @user_a.family)
    import.ndjson_file.attach(io: StringIO.new("{}\n"), filename: "import.ndjson", content_type: "application/x-ndjson")

    sign_in @user_b

    get rails_blob_path(import.ndjson_file)

    assert_response :not_found
  end

  test "user can access family document within their own family" do
    document = family_documents(:tax_return)
    document.file.attach(io: StringIO.new("Family A Tax Return"), filename: "tax.pdf", content_type: "application/pdf")

    sign_in @user_a

    get rails_blob_path(document.file)

    assert_response :redirect
    follow_redirect!
    assert_response :success
  end

  test "user cannot access family document from a different family" do
    document = family_documents(:tax_return)
    document.file.attach(io: StringIO.new("Family A Tax Return"), filename: "tax.pdf", content_type: "application/pdf")

    sign_in @user_b

    get rails_blob_path(document.file)

    assert_response :not_found
  end

  test "user can access a receipt scan file within their own family" do
    scan = receipt_scans(:processing)
    scan.file.attach(io: StringIO.new("Family A Receipt"), filename: "receipt.jpg", content_type: "image/jpeg")

    sign_in @user_a

    get rails_blob_path(scan.file)

    assert_response :redirect
    follow_redirect!
    assert_response :success
  end

  test "user cannot access a receipt scan file from a different family" do
    scan = receipt_scans(:processing)
    scan.file.attach(io: StringIO.new("Family A Receipt"), filename: "receipt.jpg", content_type: "image/jpeg")

    sign_in @user_b

    get rails_blob_path(scan.file)

    assert_response :not_found
  end

  test "a family member cannot access a receipt scan file on an account not shared with them" do
    scan = receipt_scans(:processing)
    scan.file.attach(io: StringIO.new("Family A Receipt"), filename: "receipt.jpg", content_type: "image/jpeg")
    member = users(:family_member)
    scan.account.account_shares.where(user: member).destroy_all

    sign_in member

    get rails_blob_path(scan.file)

    assert_response :not_found
  end

  test "only the purchase's owner can fetch its original email" do
    purchase = purchases(:allegro_matched)
    purchase.original_email.attach(io: StringIO.new("From: a@b.c\r\n\r\nhome address"), filename: "order.eml", content_type: "message/rfc822")

    sign_in users(:family_member)
    get rails_blob_path(purchase.original_email)
    assert_response :not_found

    sign_in users(:family_admin)
    get rails_blob_path(purchase.original_email)
    assert_response :redirect
  end

  test "a purchase's receipt files follow its owner and the linked account's sharing" do
    purchase = purchases(:allegro_awaiting)
    purchase.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")
    purchase.original_email.attach(io: StringIO.new("From: a@b.c\r\n\r\nhome address"), filename: "order.eml", content_type: "message/rfc822")

    sign_in users(:family_member)
    get rails_blob_path(purchase.receipt_files.first)
    assert_response :not_found

    shared_entry = accounts(:credit_card).entries.create!(name: "Allegro", date: Date.current, amount: 249.99, currency: "USD", entryable: Transaction.new)
    purchase.update!(linked_transaction: shared_entry.entryable, status: :matched)
    get rails_blob_path(purchase.receipt_files.first)
    assert_response :redirect
    get rails_blob_path(purchase.original_email)
    assert_response :not_found

    sign_in users(:family_admin)
    get rails_blob_path(purchase.receipt_files.first)
    assert_response :redirect
  end

  # The receipt didn't make it onto the transaction (it had no room left); the page hides it too.
  test "a linked purchase's receipt file left off the transaction follows the transaction's account" do
    purchase = purchases(:allegro_awaiting)
    purchase.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")
    hidden = Account.create!(family: purchase.family, owner: users(:family_member), name: "Member's", balance: 0, currency: "USD", accountable: Depository.new)
    entry = hidden.entries.create!(name: "Allegro", date: Date.current, amount: 249.99, currency: "USD", entryable: Transaction.new)
    purchase.update!(linked_transaction: entry.entryable, status: :matched)

    sign_in users(:family_admin)
    get rails_blob_path(purchase.receipt_files.first)
    assert_response :not_found
  end

  test "every attachment is either access-checked or intentionally public" do
    assert_empty unchecked_attachment_owners, "Add new attachment owners to PROTECTED_RECORD_TYPES or mark them public here"
  end

  # Tests and migrations build throwaway models with Class.new; they stay in
  # ActiveRecord::Base.descendants until garbage collected.
  test "attachment owner check skips anonymous models" do
    anonymous = Class.new(ApplicationRecord) do
      self.table_name = "accounts"
      has_one_attached :file
    end
    assert_includes ActiveRecord::Base.descendants, anonymous

    owners = assert_nothing_raised { unchecked_attachment_owners }
    # An unnamed owner would show up without a record type, as "#file".
    assert_empty owners.grep(/\A#/)
  end

  # Logos and avatars are not sensitive. Archived exports have no owning family;
  # ArchivedExportsController releases them by download token.
  PUBLIC_ATTACHMENTS = %w[User#profile_image ArchivedExport#export_file Account#logo Merchant#logo].freeze

  private

    def unchecked_attachment_owners
      Rails.application.eager_load!
      app_dir = Rails.root.join("app").to_s

      ActiveRecord::Base.descendants.reject(&:abstract_class?).flat_map do |model|
        # Anonymous models have no name to look up and are never stored as an attachment's record_type.
        next [] unless model.name&.safe_constantize == model
        # Only the app's own models; framework records (Active Storage, Action Text, ...) are not served here.
        next [] unless Object.const_source_location(model.name)&.first.to_s.start_with?(app_dir)

        model.reflect_on_all_attachments.filter_map do |reflection|
          record_type = model.base_class.name
          next if record_type.in?(ActiveStorageAttachmentAuthorization::PROTECTED_RECORD_TYPES)
          next if reflection.name == :logo && record_type.end_with?("Item")

          attachment = "#{record_type}##{reflection.name}"
          attachment unless attachment.in?(PUBLIC_ATTACHMENTS)
        end
      end.uniq
    end

    def attach_family_export(family)
      export = family.family_exports.create!(status: :completed)
      export.export_file.attach(io: StringIO.new("zip"), filename: "export.zip", content_type: "application/zip")
      export
    end

    def sign_out(user)
      # Deleting through the controller de-authenticates mid-loop and later
      # deletes silently no-op; destroy directly, no order to break.
      user.sessions.destroy_all
    end

    def with_protected_record_types(*types)
      previous_types = ActiveStorageAttachmentAuthorization::PROTECTED_RECORD_TYPES
      ActiveStorageAttachmentAuthorization.send(:remove_const, :PROTECTED_RECORD_TYPES)
      ActiveStorageAttachmentAuthorization.const_set(:PROTECTED_RECORD_TYPES, types.flatten.freeze)

      yield
    ensure
      ActiveStorageAttachmentAuthorization.send(:remove_const, :PROTECTED_RECORD_TYPES)
      ActiveStorageAttachmentAuthorization.const_set(:PROTECTED_RECORD_TYPES, previous_types)
    end
end
