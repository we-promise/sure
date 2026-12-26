require "test_helper"

class AccountDocumentsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:depository)
    @bill = @user.family.recurring_transactions.create!(name: "Home insurance", amount: 64, currency: "USD",
      account: @account, expected_day_of_month: 5, last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date, status: "active", manual: true)
  end

  test "adds a named document linked to a bill" do
    assert_difference -> { @account.documents.count }, 1 do
      post account_documents_path, params: { account_document: {
        file: pdf, name: "Policy 2027", category: "insurance", account_id: @account.id, recurring_transaction_id: @bill.id } }
    end

    document = @account.documents.sole
    assert_equal [ "Policy 2027", "insurance", @bill ], [ document.name, document.category, document.recurring_transaction ]
    assert_redirected_to account_path(@account, tab: "documents")
  end

  test "names a document after its file when no name is given" do
    post account_documents_path, params: { account_document: { file: pdf, name: " ", category: "other", account_id: @account.id } }

    assert_equal "contract", @account.documents.sole.name
  end

  test "rejects a file that is neither a PDF nor an image" do
    assert_no_difference "AccountDocument.count" do
      post account_documents_path, params: { account_document: {
        file: fixture_file_upload("test.txt", "application/pdf"), category: "other", account_id: @account.id } }
    end

    assert_response :unprocessable_entity
  end

  test "asks for a file" do
    assert_no_difference "AccountDocument.count" do
      post account_documents_path, params: { account_document: { category: "other", account_id: @account.id } }
    end

    assert_response :unprocessable_entity
  end

  test "does not attach an existing file by its signed id" do
    other = create_document(account: accounts(:investment))

    assert_no_difference "AccountDocument.count" do
      post account_documents_path, params: { account_document: {
        file: other.file.blob.signed_id, category: "other", account_id: @account.id } }
    end
  end

  test "renames a document and links it to a bill" do
    document = create_document

    patch account_document_path(document), params: { account_document: {
      name: "Signed contract", category: "contract", account_id: @account.id, recurring_transaction_id: @bill.id } }

    assert_equal [ "Signed contract", @bill ], [ document.reload.name, document.recurring_transaction ]
  end

  test "shows the form, the account tab list and the bill's documents" do
    create_document(recurring_transaction: @bill)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    get new_account_document_path(account_id: @account.id)
    assert_response :success

    get account_documents_path(account_id: @account.id), headers: { "Turbo-Frame" => "tab" }
    assert_select "p", text: "Contract"
    assert_select "a[href=?]", bill_path(@bill)

    get bill_path(@bill), headers: { "Turbo-Frame" => "drawer" }
    assert_response :success
    assert_select "p", text: "Contract"
  end

  test "the account page offers the documents tab" do
    get account_path(@account, tab: "documents")

    assert_select "turbo-frame[src=?]", account_documents_path(account_id: @account.id)
  end

  test "deletes a document" do
    document = create_document

    assert_difference "AccountDocument.count", -1 do
      delete account_document_path(document)
    end
  end

  test "keeps the documents of a deleted account for its owner only" do
    account = accounts(:credit_card)
    document = create_document(account: account)
    owner = account.owner

    account.destroy!

    assert_equal [ nil, owner ], [ document.reload.account, document.owner ]
    assert document.file.attached?
    assert_not document.readable_by?(users(:family_member))

    get account_documents_path
    assert_response :success
    assert_select "p", text: "Contract"
  end

  test "deletes only the documents linked to nothing" do
    filed = create_document
    linked = create_document(account: nil, recurring_transaction: @bill)
    unused = create_document(account: nil)
    someone_elses = create_document(account: nil, owner: users(:family_member))

    delete destroy_unused_account_documents_path

    assert_equal [ filed, linked, someone_elses ].map(&:id).sort, AccountDocument.pluck(:id).sort
    assert_not AccountDocument.exists?(unused.id)
  end

  test "adds a document without an account" do
    post account_documents_path, params: { account_document: { file: pdf, category: "other", account_id: "" } }

    assert_equal [ nil, @user ], [ AccountDocument.sole.account, AccountDocument.sole.owner ]
  end

  test "a family reset removes documents" do
    create_document
    PlaidItem.any_instance.stubs(:remove_plaid_item)

    Family::FinancialDataReset.new(family: @user.family, dry_run: false, confirmed: true).call

    assert_equal 0, AccountDocument.count
  end

  test "a read-only member reads documents but cannot add, change or delete them" do
    account = accounts(:credit_card)
    document = create_document(account: account)
    sign_in users(:family_member)

    get account_document_path(document)
    assert_match "/rails/active_storage/blobs/", response.location

    assert_no_difference "AccountDocument.count" do
      post account_documents_path, params: { account_document: { file: pdf, category: "other", account_id: account.id } }
      delete account_document_path(document)
    end
    patch account_document_path(document), params: { account_document: { name: "Changed", category: "other", account_id: account.id } }
    assert_equal "Contract", document.reload.name
  end

  test "documents of an account that is not shared stay private" do
    account = accounts(:investment)
    account.account_shares.destroy_all
    document = create_document(account: account)
    blob_url = rails_blob_path(document.file, only_path: true)
    sign_in users(:family_member)

    get account_document_path(document)
    assert_response :not_found

    get blob_url
    assert_response :not_found
  end

  private
    def pdf
      path = Rails.root.join("tmp/contract.pdf")
      path.write("%PDF-1.4\n%%EOF\n")
      fixture_file_upload(path, "application/pdf")
    end

    def create_document(account: @account, **attributes)
      attributes[:owner] ||= @user
      AccountDocument.create!(family: @user.family, account: account, name: "Contract", category: "contract", **attributes,
        file: { io: StringIO.new("%PDF-1.4\n%%EOF\n"), filename: "contract.pdf", content_type: "application/pdf" })
    end
end
