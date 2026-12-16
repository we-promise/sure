require "test_helper"

class ReceiptScansControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper
  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:depository)
    use_ai_routes
  end

  test "redirects when no routed AI model can read receipts" do
    set_preview(true)
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])

    get new_receipt_scan_url

    assert_redirected_to root_path
  end

  test "opened in the modal without AI, the scan sends the whole page back with the alert" do
    set_preview(true)
    use_no_ai
    alert = Ai.availability(:scan_receipt, family: @user.family, user: @user).message_for(@user)

    get new_receipt_scan_url, headers: { "Turbo-Frame" => "modal", "Referer" => transactions_url }

    assert_response :success
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", transactions_url
    assert_equal alert, flash[:alert]
  end

  test "outside a frame, a scan without AI redirects back with the alert" do
    set_preview(true)
    use_no_ai
    alert = Ai.availability(:scan_receipt, family: @user.family, user: @user).message_for(@user)

    get new_receipt_scan_url, headers: { "Referer" => transactions_url }

    assert_redirected_to transactions_url
    assert_equal alert, flash[:alert]
  end

  test "transactions page hides receipt scanning when no routed AI model can read receipts" do
    set_preview(true)
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])

    get transactions_url

    assert_select "a[href='#{new_receipt_scan_path}']", count: 0
  end

  test "the scan dialog says receipts can't be read instead of redirecting inside the modal" do
    set_preview(true)
    ReceiptScan.stubs(:extraction_available?).returns(false)

    get new_receipt_scan_url, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_includes response.body, ERB::Util.html_escape(I18n.t("receipt_scans.unavailable"))
    assert_select "input[type=file]", count: 0
  end

  test "redirects without preview" do
    set_preview(false)

    get new_receipt_scan_url

    assert_redirected_to root_path
    assert_match(/preview/i, flash[:alert])
  end

  test "renders the upload form with preview" do
    set_preview(true)

    get new_receipt_scan_url

    assert_response :success
    assert_select "input[type=file][name='receipt_scan[files][]'][multiple]"
    assert_select "select[name='receipt_scan[account_id]'] option[value='#{@account.id}']"
  end

  test "creates and redirects to transaction" do
    set_preview(true)

    assert_difference "ReceiptScan.count", 1 do
      post receipt_scans_url, params: { receipt_scan: { account_id: @account.id, files: [ receipt_upload ] } }
    end

    scan = ReceiptScan.order(:created_at).last
    assert_redirected_to transactions_path
    assert_equal I18n.t("receipt_scans.create.success"), flash[:notice]
    assert_equal @user, scan.user
  end

  test "rejects foreign account" do
    set_preview(true)
    other = families(:empty).accounts.create!(name: "X", balance: 0, currency: "USD", accountable: Depository.new, owner: users(:empty))

    assert_no_difference "ReceiptScan.count" do
      post receipt_scans_url, params: { receipt_scan: { account_id: other.id, files: [ receipt_upload ] } }
    end

    assert_response :unprocessable_entity
  end

  test "rejects a family account shared read-only with the uploader" do
    member = users(:family_member)
    sign_in member
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    read_only = accounts(:credit_card)
    assert_equal "read_only", read_only.account_shares.find_by(user: member).permission

    get new_receipt_scan_url
    assert_select "select[name='receipt_scan[account_id]'] option[value='#{read_only.id}']", count: 0

    assert_no_difference "ReceiptScan.count" do
      post receipt_scans_url, params: { receipt_scan: { account_id: read_only.id, files: [ receipt_upload ] } }
    end

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("receipt_scans.create.account_required")
  end

  test "shows the upload error" do
    set_preview(true)

    post receipt_scans_url, params: { receipt_scan: { account_id: @account.id, files: Array.new(6) { receipt_upload } } }

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("receipt_scans.errors.too_many_files", count: ReceiptScan::MAX_FILES)
  end

  test "transaction page shows the receipt panel" do
    set_preview(true)
    entry = entries(:transaction)
    scan = attach_receipt(entry, status: "needs_review", merchant: "Corner Grocer", nip: "5260250274",
      review_reasons: [ { "reason" => "items_total_mismatch", "items_total" => "45.0", "total" => "50.0" } ])
    scan.purchase.items.create!(name: "Cheese", amount: 30, discount: 0, category: categories(:food_and_drink))

    get transaction_url(entry)

    assert_response :success
    assert_includes response.body, "Corner Grocer"
    assert_includes response.body, "Cheese"
    assert_includes response.body, ERB::Util.html_escape(categories(:food_and_drink).name)
    assert_includes response.body, I18n.t("transactions.receipt.status.needs_review")
    assert_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.items_total_mismatch"))
  end

  test "transaction page hides the receipt panel without preview" do
    set_preview(false)
    entry = entries(:transaction)
    attach_receipt(entry)

    get transaction_url(entry)

    assert_response :success
    assert_not_includes response.body, I18n.t("transactions.receipt.status.completed")
  end

  test "transaction page says a receipt couldn't be read" do
    set_preview(true)
    entry = entries(:transaction)
    attach_receipt(entry, status: "failed")

    get transaction_url(entry)

    assert_response :success
    assert_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.status.failed"))
  end

  test "transaction page shows a receipt's due date in the family date format" do
    set_preview(true)
    @user.family.update!(date_format: "%d/%m/%Y")
    entry = entries(:transaction)
    attach_receipt(entry, due_on: Date.new(2026, 12, 31))

    get transaction_url(entry)

    assert_response :success
    assert_includes response.body, "31/12/2026"
  end

  test "transaction page opens without a receipt panel for a purchase that wasn't scanned" do
    set_preview(true)
    entry = entries(:transaction)
    Purchase.create!(family: @user.family, user: @user, source: :receipt, linked_transaction: entry.entryable, merchant: "Corner Grocer")

    get transaction_url(entry)

    assert_response :success
    assert_not_includes response.body, I18n.t("transactions.receipt.status.processing")
    assert_not_includes response.body, "Corner Grocer"
  end

  test "transaction page shows a receipt still being read" do
    set_preview(true)
    entry = entries(:transaction)
    attach_receipt(entry, status: "processing")

    get transaction_url(entry)

    assert_response :success
    assert_includes response.body, I18n.t("transactions.receipt.status.processing")
  end

  test "the deferred split reason says to wait while the payment is pending" do
    set_preview(true)
    entry = entries(:transaction)
    entry.entryable.update!(extra: { "plaid" => { "pending" => true } })
    attach_receipt(entry, status: "needs_review", review_reasons: [ { "reason" => "split_after_booking" } ])

    get transaction_url(entry)

    assert_response :success
    assert_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.split_after_booking"))
    assert_not_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.split_after_booking_booked"))
  end

  test "the deferred split reason says the split can be made once the payment is booked" do
    set_preview(true)
    entry = entries(:transaction)
    attach_receipt(entry, status: "needs_review", review_reasons: [ { "reason" => "split_after_booking" } ])

    get transaction_url(entry)

    assert_response :success
    assert_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.split_after_booking_booked"))
    assert_not_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.split_after_booking"))
  end

  test "split advice goes once the payment is split, the other reasons stay" do
    set_preview(true)
    entry = entries(:transaction)
    attach_receipt(entry, status: "needs_review",
      review_reasons: [ { "reason" => "split_after_booking" }, { "reason" => "split_after_review" }, { "reason" => "items_total_mismatch" } ])
    entry.split!([ { name: "Part 1", amount: 6 }, { name: "Part 2", amount: 4 } ])

    get transaction_url(entry)

    assert_response :success
    assert_not_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.split_after_booking_booked"))
    assert_not_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.split_after_review"))
    assert_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.items_total_mismatch"))
  end

  test "the receipt links only to matches that still exist and the user can open" do
    set_preview(true)
    entry = entries(:transaction)
    kept = create_transaction(account: @account, amount: 10, name: "Kept candidate")
    deleted = create_transaction(account: @account, amount: 10, name: "Deleted candidate")
    foreign = families(:empty).accounts.create!(name: "X", balance: 0, currency: "USD", accountable: Depository.new, owner: users(:empty))
    foreign_entry = create_transaction(account: foreign, amount: 10, name: "Foreign")
    attach_receipt(entry, status: "needs_review", review_reasons: [
      { "reason" => "possible_duplicates", "entry_ids" => [ kept.id, deleted.id, foreign_entry.id ] },
      { "reason" => "duplicate_receipt", "entry_id" => deleted.id }
    ])
    deleted.destroy!

    get transaction_url(entry)

    assert_response :success
    assert_select "a[href='#{transaction_path(kept)}']", count: 1
    assert_select "a[href='#{transaction_path(deleted)}']", count: 0
    assert_select "a[href='#{transaction_path(foreign_entry)}']", count: 0
    assert_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.duplicate_receipt"))
  end

  test "the receipt's line items have a visible heading" do
    set_preview(true)
    entry = entries(:transaction)
    attach_receipt(entry).purchase.items.create!(name: "Milk", amount: 4)

    get transaction_url(entry)

    assert_select "h3", text: I18n.t("transactions.receipt.line_items")
    assert_includes response.body, I18n.t("transactions.receipt.uncategorized")
  end

  test "a receipt left unsplit for review says why" do
    set_preview(true)
    entry = entries(:transaction)
    attach_receipt(entry, status: "needs_review", review_reasons: [ { "reason" => "split_after_review" } ])

    get transaction_url(entry)

    assert_includes response.body, ERB::Util.html_escape(I18n.t("transactions.receipt.reasons.split_after_review"))
  end

  test "transactions page links to receipt scanning for preview users" do
    set_preview(true)

    get transactions_url

    assert_select "a[href='#{new_receipt_scan_path}']"
  end

  test "transactions page hides receipt scanning without preview" do
    set_preview(false)

    get transactions_url

    assert_select "a[href='#{new_receipt_scan_path}']", count: 0
  end

  private
    def set_preview(enabled)
      @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => enabled))
    end

    def receipt_upload
      fixture_file_upload("receipts/rotated.jpg", "image/jpeg")
    end
end
