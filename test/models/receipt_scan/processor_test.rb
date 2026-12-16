require "test_helper"

class ReceiptScan::ProcessorTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @account = accounts(:depository)
    @food = categories(:food_and_drink)
    @household = @family.categories.create!(name: "Household", color: "#000000")
    @date = Date.current - 2.days
    use_ai_routes
  end

  test "creates placeholder and queues the run that reads it" do
    scan = nil
    assert_enqueued_with(job: Ai::GenerationJob) do
      scan = upload("rotated.jpg", "image/jpeg")
    end
    assert_equal [ scan.id ], Ai::GenerationRun.find_by!(family: @family, feature: "scan_receipt").items.pluck(:item_id)

    entry = scan.linked_transaction.entry
    assert scan.processing?
    assert_equal I18n.t("receipt_scans.placeholder_name"), entry.name
    assert_equal 0, entry.amount
    assert_equal Date.current, entry.date
    assert_equal "processing", scan.linked_transaction.receipt_scan.status
    assert_equal "image/jpeg", scan.file.content_type
    assert_equal [ scan.file.blob_id ], scan.linked_transaction.attachments.map(&:blob_id)
  end

  test "rejects six files" do
    files = Array.new(6) { uploaded("rotated.jpg", "image/jpeg") }

    assert_raises(ReceiptScan::InvalidUpload) do
      ReceiptScan.create_from_upload!(family: @family, user: @user, account: @account, uploads: files)
    end
  end

  test "a scan whose reading can't be queued waits in its run for delivery" do
    Ai::GenerationJob.any_instance.expects(:enqueue).raises(RedisClient::CannotConnectError)

    scan = upload("rotated.jpg", "image/jpeg")

    assert scan.reload.processing?
    assert Ai::GenerationRun.find_by!(family: @family, feature: "scan_receipt").next_job.present?
    assert DebugLogEntry.exists?(category: "ai", level: "error", family: @family)
  end

  test "only the first file is read; every file is attached to the transaction" do
    scan = ReceiptScan.create_from_upload!(family: @family, user: @user, account: @account,
                                           uploads: [ uploaded("rotated.jpg", "image/jpeg"), uploaded("receipt.pdf", "application/pdf") ])
    requests = stub_ai(:scan_receipt, returns: receipt_ai_answer(date: @date.iso8601))

    process(scan)

    assert_equal "image/jpeg", scan.file.content_type
    assert_equal [ "application/pdf", "image/jpeg" ], scan.linked_transaction.attachments.map(&:content_type).sort
    assert_equal [ "image/jpeg" ], requests.sole.attachments.map(&:content_type)
  end

  test "rejects a PDF to read that is longer than a receipt" do
    DocumentFile.any_instance.stubs(:page_count).returns(Ai::Generations::ScanReceipt::MAX_PAGES + 1)

    error = assert_raises(ReceiptScan::InvalidUpload) { upload("receipt.pdf", "application/pdf") }

    assert_match "more than #{Ai::Generations::ScanReceipt::MAX_PAGES} pages", error.message
  end

  test "a photo is stored cleaned: upright and without its metadata" do
    scan = upload("rotated.jpg", "image/jpeg")

    image = Vips::Image.new_from_buffer(scan.file.download, "")
    assert_operator image.height, :>, image.width, "the fixture's landscape pixels are turned upright"
    assert_empty image.get_fields.grep(/exif|GPS/)
  end

  test "rejects an account moved to another family before the scan is saved" do
    stale = Account.find(@account.id)
    @account.update_columns(family_id: families(:empty).id)

    assert_raises(ReceiptScan::InvalidUpload) do
      ReceiptScan.create_from_upload!(family: @family, user: @user, account: stale, uploads: [ uploaded("rotated.jpg", "image/jpeg") ])
    end
  end

  test "rejects an upload to an account whose deletion started after the caller checked it" do
    stale = Account.find(@account.id)
    @account.update_columns(status: "pending_deletion")

    assert_no_difference [ "ReceiptScan.count", "Entry.count" ] do
      error = assert_raises(ReceiptScan::InvalidUpload) do
        ReceiptScan.create_from_upload!(family: @family, user: @user, account: stale, uploads: [ uploaded("rotated.jpg", "image/jpeg") ])
      end
      assert_equal I18n.t("receipt_scans.errors.account_not_writable"), error.message
    end
  end

  test "files that can't be stored leave no scan, transaction or run behind" do
    ActiveStorage::Blob.any_instance.stubs(:upload_without_unfurling).raises(StandardError, "storage down")

    assert_no_difference [ "ReceiptScan.count", "Entry.count", "Ai::GenerationRun.count" ] do
      assert_raises(StandardError) { upload("rotated.jpg", "image/jpeg") }
    end
  end

  test "an upload rejected under the locks purges the files it stored" do
    member = users(:family_member)
    Account.stubs(:writable_by).with(member).returns(Account.none)
    service = ActiveStorage::Blob.service

    assert_no_difference "ActiveStorage::Blob.count" do
      keys = stored_keys do
        assert_raises(ReceiptScan::InvalidUpload) do
          ReceiptScan.create_from_upload!(family: @family, user: member, account: @account, uploads: [ uploaded("rotated.jpg", "image/jpeg") ])
        end
      end
      assert_equal 1, keys.size
      assert service.exist?(keys.first), "the file was stored before access was checked"

      perform_enqueued_jobs(only: ActiveStorage::PurgeJob)

      assert_not service.exist?(keys.first)
    end
  end

  test "rejects a part that isn't a file" do
    [ "not a file", { "filename" => "x.jpg" } ].each do |part|
      assert_raises(ReceiptScan::InvalidUpload) do
        ReceiptScan.create_from_upload!(family: @family, user: @user, account: @account, uploads: [ part ])
      end
    end
  end

  test "rejects an uploader who lost write access to the account" do
    member = users(:family_member)
    Account.stubs(:writable_by).with(member).returns(Account.none)

    assert_raises(ReceiptScan::InvalidUpload) do
      ReceiptScan.create_from_upload!(family: @family, user: member, account: @account, uploads: [ uploaded("rotated.jpg", "image/jpeg") ])
    end
  end

  test "rejects txt" do
    assert_raises(ReceiptScan::InvalidUpload) do
      ReceiptScan.create_from_upload!(family: @family, user: @user, account: @account,
                                       uploads: [ Rack::Test::UploadedFile.new(file_fixture("test.txt"), "text/plain") ])
    end
  end

  test "fills placeholder and splits by category" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert scan.completed?
    assert_equal "Corner Grocer", entry.name
    assert_equal @date, entry.date
    assert_equal BigDecimal("50.00"), entry.amount
    assert entry.split_parent?
    assert_equal({ @food.id => BigDecimal("30.00"), @household.id => BigDecimal("20.00") },
                 entry.child_entries.to_h { [ _1.entryable.category_id, _1.amount ] })
    assert_equal "completed", entry.entryable.receipt_scan.status
    assert_equal "Corner Grocer", entry.entryable.purchase.merchant
  end

  test "stores the reading on the scan's purchase" do
    scan = upload("rotated.jpg", "image/jpeg")
    assert_equal [ scan.linked_transaction, "receipt", nil ], [ scan.purchase.linked_transaction, scan.purchase.source, scan.purchase.merchant ]
    stub_extraction(nip: "526-104-08-28", due_date: (@date + 14.days).iso8601, payment_method: "mixed",
                    line_items: [ item("Cheese", "30.00", "Food & Drink").merge("discount" => 2.5, "quantity" => 2), item("Bag", "1", nil).merge("amount" => nil) ])

    process(scan)

    purchase = scan.reload.purchase
    assert_equal [ "receipt", "Corner Grocer", "5261040828", @date, @date + 14.days, "USD", "mixed" ],
                 [ purchase.document_kind, purchase.merchant, purchase.nip, purchase.ordered_on, purchase.due_on, purchase.currency, purchase.payment_method ]
    assert_equal [ [ "Cheese", BigDecimal("2"), BigDecimal("27.5"), BigDecimal("2.5"), @food ], [ "Bag", BigDecimal("1"), nil, BigDecimal("0"), nil ] ],
                 purchase.items.map { [ _1.name, _1.quantity, _1.amount, _1.discount, _1.category ] }
    assert_equal "Corner Grocer", purchase.ai_metadata.dig("raw_output", "merchant")
  end

  test "reading a receipt again replaces what was stored" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    process(scan)
    scan.reload.update!(status: :processing)
    Ai::GenerationRun.enqueue(:scan_receipt, family: @family, ids: [ scan.id ])
    stub_extraction(merchant: "Other Grocer", line_items: [ item("Soap", "50.00", nil) ])

    process(scan)

    assert_equal "Other Grocer", scan.reload.purchase.merchant
    assert_equal [ "Soap" ], scan.purchase.items.map(&:name)
  end

  test "a total read with more decimals than the currency has is rounded to it" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(total: BigDecimal("10.005"), currency: "USD",
                    line_items: [ item("Cheese", "5.0025", "Food & Drink"), item("Soap", "5.0025", "Household") ])

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_equal BigDecimal("10.01"), entry.amount
    assert_equal entry.amount, entry.child_entries.sum(:amount)
  end

  test "a receipt in a currency with more decimals than an amount stores splits to the stored decimals" do
    @account.update!(currency: "BTC")
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(total: BigDecimal("0.001"), currency: "BTC",
                    line_items: [ item("Cheese", "0.00036", "Food & Drink"), item("Soap", "0.00036", "Household"),
                                  item("Gift card", "0.00028", "Not a category") ])

    process(scan)

    entry = scan.reload.linked_transaction.entry.reload
    assert entry.split_parent?
    assert_equal BigDecimal("0.001"), entry.amount
    assert_equal entry.amount, entry.child_entries.sum(:amount)
  end

  test "a total that rounds to nothing isn't a reading to stop at" do
    assert_not ReceiptScan::Processor.acceptable?(receipt_ai_answer(total: 0.004, currency: "USD"), account: @account, today: Date.current)
    assert ReceiptScan::Processor.acceptable?(receipt_ai_answer(total: 0.005, currency: "USD"), account: @account, today: Date.current)
  end

  test "single category sets category without split" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_not entry.split_parent?
    assert_equal @food, entry.entryable.category
  end

  test "merges into existing bank transaction" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder_entry = scan.linked_transaction.entry
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])

    process(scan)

    assert_not Entry.exists?(placeholder_entry.id)
    assert_equal bank.entryable, scan.reload.linked_transaction
    assert_equal [ scan.file.blob_id ], bank.entryable.attachments.map(&:blob_id)
    assert_equal "Corner Grocer", bank.entryable.reload.purchase.merchant
    assert_equal @food, bank.entryable.category
  end

  test "the bank transaction is locked with the placeholder, in id order as a bulk edit locks them" do
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder_id = scan.linked_transaction.id
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new(id: "00000000-0000-4000-8000-000000000001"))
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    locked = []
    callback = lambda do |*, payload|
      next unless payload[:sql].match?(/FROM "transactions" WHERE .* FOR UPDATE/)

      binds = payload[:type_casted_binds]
      locked << (binds.respond_to?(:call) ? binds.call : binds)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { process(scan) }

    # One query, ordered by id, locks both.
    assert_equal [ bank.entryable_id, placeholder_id ].sort, locked.first.sort
    assert_equal bank.entryable, scan.reload.linked_transaction
  end

  test "a payment matched under the locks other than the one locked first is left to the user" do
    first = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                          amount: BigDecimal("50.00"), entryable: Transaction.new)
    other = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date, currency: "USD",
                          amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder = scan.linked_transaction
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    ReceiptScan::Matcher.any_instance.stubs(:result)
      .returns(ReceiptScan::Matcher::Result.new(kind: :single, entries: [ first ]))
      .then.returns(ReceiptScan::Matcher::Result.new(kind: :single, entries: [ other ]))

    process(scan)

    assert_equal placeholder, scan.reload.linked_transaction
    assert_nil other.entryable.reload.purchase
    assert_includes scan.review_reasons, { "reason" => "possible_duplicates", "entry_ids" => [ other.id ] }
  end

  test "what the user added to the placeholder moves to the bank transaction" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD", notes: "From the bank",
                         amount: BigDecimal("50.00"), entryable: Transaction.new(tags: [ tags(:one) ]))
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder = scan.linked_transaction
    placeholder.update!(tags: [ tags(:two) ])
    placeholder.entry.update!(notes: "Team lunch")
    placeholder.attachments.attach(io: file_fixture("receipts/rotated.jpg").open, filename: "extra.jpg", content_type: "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])

    process(scan)

    transaction = bank.entryable.reload
    assert_equal transaction, scan.reload.linked_transaction
    assert_equal [ tags(:one), tags(:two) ].sort_by(&:id), transaction.tags.sort_by(&:id)
    assert_equal "From the bank\n\nTeam lunch", bank.reload.notes
    assert_includes transaction.attachments.map { _1.filename.to_s }, "extra.jpg"
    assert_equal 2, transaction.attachments.count
  end

  test "a split made from a receipt keeps the transaction's tags" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new(tags: [ tags(:one) ]))
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])

    process(scan)

    assert bank.reload.split_parent?
    bank.child_entries.each { assert_equal [ tags(:one) ], _1.entryable.tags.to_a }
  end

  test "a placeholder the user edited while it was read isn't merged away" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder = scan.linked_transaction
    stub_ai(:scan_receipt) do
      placeholder.update!(category: @household)
      placeholder.lock_attr!(:category_id)
      receipt_ai_answer(date: @date.iso8601, line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    end

    process(scan)

    assert_equal placeholder, scan.reload.linked_transaction
    assert_equal @household, placeholder.reload.category
    assert_nil bank.entryable.reload.purchase
    assert_equal [ bank.id ], scan.review_reasons.find { _1["reason"] == "possible_duplicates" }["entry_ids"]
  end

  test "a scan whose uploader moved to another family with the account while it waited is read there once" do
    account = Account.create!(family: @family, owner: @user, name: "Receipts Checking", balance: 100, currency: "USD", accountable: Depository.new)
    scan = ReceiptScan.create_from_upload!(family: @family, user: @user, account:, uploads: [ uploaded("rotated.jpg", "image/jpeg") ])
    requests = stub_extraction
    other = families(:empty)
    @user.transfer_to_family!(other, role: "admin")

    process(scan)

    assert_equal 1, requests.size
    assert scan.reload.completed?
    assert_equal other, scan.family
    assert_equal BigDecimal("50.00"), scan.linked_transaction.entry.amount
    assert_equal account, scan.linked_transaction.entry.account
  end

  test "a placeholder deleted while the receipt was read ends the run quietly" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_ai(:scan_receipt) do
      Entry.find(scan.linked_transaction.entry.id).destroy!
      receipt_ai_answer(date: @date.iso8601)
    end

    assert_no_difference -> { DebugLogEntry.where(source: "ReceiptScan::Processor").count } do
      assert_nothing_raised { process(scan) }
    end
    assert_not ReceiptScan.exists?(scan.id)
    assert_not Ai::GenerationRun.exists?(family: @family, feature: "scan_receipt")
  end

  test "files uploaded before a later one fails are deleted, and so is the one that failed" do
    blob_count = ActiveStorage::Blob.count
    service = ActiveStorage::Blob.service
    stored_keys = []
    upload = service.method(:upload)
    # The second upload stores its bytes and then fails, as a connection lost after the write.
    service.define_singleton_method(:upload) do |key, *args, **options|
      upload.call(key, *args, **options).tap { stored_keys << key }
      raise StandardError, "storage down" if stored_keys.size == 2
    end

    begin
      error = assert_raises(StandardError) do
        ReceiptScan.create_from_upload!(family: @family, user: @user, account: @account,
                                         uploads: [ uploaded("rotated.jpg", "image/jpeg"), uploaded("rotated.jpg", "image/jpeg") ])
      end
    ensure
      service.singleton_class.remove_method(:upload)
    end
    perform_enqueued_jobs(only: ActiveStorage::PurgeJob)

    assert_equal "storage down", error.message
    assert_equal blob_count, ActiveStorage::Blob.count
    assert_equal 2, stored_keys.size
    stored_keys.each { |key| assert_not service.exist?(key), "both files' bytes are deleted" }
  end

  test "an upload's error stands when its files can't be queued for deletion, and they are deleted at once" do
    member = users(:family_member)
    Account.stubs(:writable_by).with(member).returns(Account.none)
    ActiveStorage::Blob.any_instance.stubs(:purge_later).raises(RedisClient::CannotConnectError)
    error = nil

    assert_no_difference "ActiveStorage::Blob.count" do
      keys = stored_keys do
        error = assert_raises(ReceiptScan::InvalidUpload) do
          ReceiptScan.create_from_upload!(family: @family, user: member, account: @account,
                                           uploads: [ uploaded("rotated.jpg", "image/jpeg"), uploaded("rotated.jpg", "image/jpeg") ])
        end
      end
      assert_equal 2, keys.size
      keys.each { assert_not ActiveStorage::Blob.service.exist?(_1), "deleted without waiting for a job" }
    end
    assert_equal I18n.t("receipt_scans.errors.account_not_writable"), error.message
  end

  # Two scans can pick the same bank entry before either has merged: the second must
  # see the first one's receipt once it holds the entry's lock.
  test "a bank transaction another receipt merged into meanwhile isn't taken twice" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    bank.entryable # the matcher hands over this instance, loaded before the other receipt lands
    ReceiptScan::Matcher.any_instance.stubs(:result).returns(ReceiptScan::Matcher::Result.new(kind: :single, entries: [ bank ]))
    attach_receipt(Transaction.find(bank.entryable_id), merchant: "First")

    process(scan)

    assert_equal "First", bank.entryable.reload.purchase.merchant
    assert_not_equal bank.entryable, scan.reload.linked_transaction
    assert_includes scan.review_reasons.map { _1["reason"] }, "duplicate_receipt"
  end

  test "a bank transaction whose amount changed after matching keeps the placeholder" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder = scan.linked_transaction
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    ReceiptScan::Matcher.any_instance.stubs(:result).returns(ReceiptScan::Matcher::Result.new(kind: :single, entries: [ bank ]))
    Entry.find(bank.id).update!(amount: BigDecimal("60.00"))

    process(scan)

    assert_equal placeholder, scan.reload.linked_transaction
    assert Entry.exists?(placeholder.entry.id)
    assert_nil bank.entryable.reload.purchase
  end

  test "a bank transaction that became a transfer after matching keeps the placeholder" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder = scan.linked_transaction
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    ReceiptScan::Matcher.any_instance.stubs(:result).returns(ReceiptScan::Matcher::Result.new(kind: :single, entries: [ bank ]))
    Transaction.find(bank.entryable_id).update!(kind: "funds_movement")

    process(scan)

    assert_equal placeholder, scan.reload.linked_transaction
    assert Entry.exists?(placeholder.entry.id)
    assert_nil bank.entryable.reload.purchase
  end

  test "a scan whose uploader lost access to the account while it was read fails and leaves it alone" do
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder = scan.linked_transaction
    answer = receipt_ai_answer(date: @date.iso8601, line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    stub_ai(:scan_receipt) do
      Account.stubs(:writable_by).with(@user).returns(Account.none)
      answer
    end

    process(scan)

    assert scan.reload.failed?
    assert_equal [ "access_lost" ], scan.review_reasons.map { _1["reason"] }
    assert_equal placeholder, scan.linked_transaction
    assert_equal 0, placeholder.entry.reload.amount
    assert_equal "failed", placeholder.reload.receipt_scan.status
    assert_nil placeholder.purchase.merchant, "what was read isn't kept on an account the uploader lost"
    assert_empty placeholder.purchase.items
  end

  test "a scan whose uploader lost access before it was read sends nothing" do
    scan = upload("rotated.jpg", "image/jpeg")
    requests = stub_extraction
    Account.stubs(:writable_by).with(@user).returns(Account.none)

    process(scan)

    assert_empty requests
    assert scan.reload.failed?
    assert_equal [ "access_lost" ], scan.review_reasons.map { _1["reason"] }
  end

  test "a scan whose uploader was deactivated before it was read sends nothing" do
    scan = upload("rotated.jpg", "image/jpeg")
    requests = stub_extraction
    @user.update_columns(active: false)

    process(scan)

    assert_empty requests
    assert scan.reload.failed?
    assert_equal [ "access_lost" ], scan.review_reasons.map { _1["reason"] }
  end

  test "a scan whose account was disabled before it was read sends nothing" do
    scan = upload("rotated.jpg", "image/jpeg")
    requests = stub_extraction
    @account.disable!

    process(scan)

    assert_empty requests
    assert scan.reload.failed?
    assert_equal [ "access_lost" ], scan.review_reasons.map { _1["reason"] }
  end

  test "a scan whose account was disabled while it was read leaves its transaction alone" do
    scan = upload("rotated.jpg", "image/jpeg")
    answer = receipt_ai_answer(date: @date.iso8601, line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    stub_ai(:scan_receipt) do
      @account.disable!
      answer
    end

    process(scan)

    assert scan.reload.failed?
    assert_equal [ "access_lost" ], scan.review_reasons.map { _1["reason"] }
    assert_equal 0, scan.linked_transaction.entry.reload.amount
  end

  test "rejects an upload from a user deactivated after the caller checked them" do
    stale = User.find(@user.id)
    @user.update_columns(active: false)

    assert_no_difference [ "ReceiptScan.count", "Entry.count" ] do
      error = assert_raises(ReceiptScan::InvalidUpload) do
        ReceiptScan.create_from_upload!(family: @family, user: stale, account: @account, uploads: [ uploaded("rotated.jpg", "image/jpeg") ])
      end
      assert_equal I18n.t("receipt_scans.errors.account_not_writable"), error.message
    end
  end

  test "a scan whose uploader moved to another family is not read" do
    scan = upload("rotated.jpg", "image/jpeg")
    requests = stub_extraction
    @user.update_column(:family_id, families(:empty).id)

    process(scan)

    assert_empty requests
    assert scan.reload.failed?
  end

  test "a scan whose uploader was deleted while it was read fails rather than stay processing" do
    member = users(:family_member)
    scan = ReceiptScan.create_from_upload!(family: @family, user: member, account: @account, uploads: [ uploaded("rotated.jpg", "image/jpeg") ])
    answer = receipt_ai_answer(date: @date.iso8601, line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    stub_ai(:scan_receipt) do
      member.destroy!
      answer
    end

    process(scan)

    assert scan.reload.failed?
  end

  test "a scan whose uploader was removed while it was read fails" do
    scan = upload("rotated.jpg", "image/jpeg")
    answer = receipt_ai_answer(date: @date.iso8601, line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    stub_ai(:scan_receipt) do
      ReceiptScan.where(id: scan.id).update_all(user_id: nil)
      answer
    end

    process(scan)

    assert scan.reload.failed?
    assert_equal 0, scan.linked_transaction.entry.amount
  end

  test "a run that fails after another run finished the scan leaves the finished scan alone" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_ai(:scan_receipt) do
      # Another run completes the scan while this one waits for the model.
      ReceiptScan.find(scan.id).update!(status: :completed)
      raise Ai::Error::InvalidOutput, "not JSON"
    end

    process(scan)

    assert scan.reload.completed?
    assert_nil scan.error
  end

  test "a category the user chose on the bank transaction is kept" do
    shopping = @family.categories.create!(name: "Shopping", color: "#000000")
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date + 1.day, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new(category: shopping))
    bank.entryable.lock_attr!(:category_id)
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])

    process(scan)

    assert_equal bank.entryable, scan.reload.linked_transaction
    assert_equal shopping, bank.entryable.reload.category
    assert_not bank.reload.split_parent?
  end

  test "merges into a pending bank transaction and defers the split" do
    pending = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date, currency: "USD",
                            amount: BigDecimal("50.00"), entryable: Transaction.new(extra: { "plaid" => { "pending" => true } }))
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])

    assert_difference -> { Entry.count }, -1 do
      process(scan)
    end

    assert_equal pending.entryable, scan.reload.linked_transaction
    assert_not pending.reload.split_parent?
    assert_includes scan.review_reasons.map { _1["reason"] }, "split_after_booking"
  end

  test "ambiguous flags with entry ids" do
    ids = Array.new(2) do |i|
      Entry.create!(account: @account, name: "CARD", date: @date + i.days, currency: "USD",
                    amount: BigDecimal("50.00"), entryable: Transaction.new).id
    end
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction

    process(scan)

    reason = scan.reload.review_reasons.find { _1["reason"] == "possible_duplicates" }
    assert scan.needs_review?
    assert_equal ids.sort, reason["entry_ids"].sort
    assert_equal BigDecimal("50.00"), scan.linked_transaction.entry.amount
  end

  test "ai unavailable flags needs review" do
    use_no_ai
    scan = upload("rotated.jpg", "image/jpeg")

    process(scan)

    assert scan.reload.needs_review?
    assert_equal [ "ai_unavailable" ], scan.review_reasons.map { _1["reason"] }
    assert scan.review_reasons.first["cause"].present?
    assert_equal "needs_review", scan.linked_transaction.receipt_scan.status
  end

  test "an answer no route can use marks the scan failed, names its transaction and logs" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_ai(:scan_receipt, raises: Ai::Error::InvalidOutput.new("not JSON"))

    assert_difference -> { DebugLogEntry.where(source: "ReceiptScan::Processor").count }, 1 do
      process(scan)
    end

    assert scan.reload.failed?
    assert_equal [ "unusable_answer" ], scan.review_reasons.map { _1["reason"] }
    assert_equal "failed", scan.linked_transaction.receipt_scan.status
    assert_equal I18n.t("receipt_scans.failed_name"), scan.linked_transaction.entry.name
  end

  test "a failed scan keeps a name the user gave its transaction" do
    scan = upload("rotated.jpg", "image/jpeg")
    entry = scan.linked_transaction.entry
    entry.update!(name: "Lunch")
    entry.lock_attr!(:name)
    stub_ai(:scan_receipt, raises: Ai::Error::InvalidOutput.new("not JSON"))

    process(scan)

    assert scan.reload.failed?
    assert_equal "Lunch", entry.reload.name
  end

  test "a model that times out leaves the scan processing for the job's retry" do
    scan = upload("rotated.jpg", "image/jpeg")
    run = Ai::GenerationRun.find_by!(family: @family, feature: "scan_receipt")
    stub_ai(:scan_receipt, raises: Ai::Error::Timeout.new("slow"))

    perform_enqueued_jobs(only: Ai::GenerationJob, at: Time.current)
    assert scan.reload.processing?
    retry_job = enqueued_jobs.select { _1[:job] == Ai::GenerationJob }.sole
    assert_equal run.id, ActiveJob::Arguments.deserialize(retry_job[:args]).second[:run_id]
    assert_operator retry_job[:at], :>, Time.current.to_f, "read again later"
  end

  test "a busy local model leaves the scan processing" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_ai(:scan_receipt, raises: Ai::Error::Busy.new("busy"))

    perform_enqueued_jobs(only: Ai::GenerationJob, at: Time.current)
    assert scan.reload.processing?
  end

  test "sends a PDF receipt as the PDF to a model that reads documents" do
    scan = upload("receipt.pdf", "application/pdf")
    requests = stub_ai(:scan_receipt, returns: receipt_ai_answer(date: @date.iso8601))

    process(scan)

    assert scan.reload.completed?
    assert_equal [ "application/pdf" ], requests.sole.attachments.map(&:content_type)
    assert_equal "pdf", scan.read_with
  end

  test "a reading with a blocking problem tries the next way, and the next upload starts from the way that worked" do
    scan = upload("rotated.jpg", "image/jpeg")
    ocr = Ai::Config::Model.new(endpoint: Ai::Config::Endpoint.new(name: :ocr, protocol: :compatible, base_url: "http://ocr.local:8080/v1", location: :local),
                                name: "unlimited-ocr-2", capabilities: %i[ocr vision], ocr_prompt: "unlimited_ocr_2")
    answers = [ receipt_ai_answer(date: @date.iso8601, total: nil), receipt_ai_answer(date: @date.iso8601), receipt_ai_answer(date: @date.iso8601) ]
    requests = stub_ai(:scan_receipt) do |request|
      next "CORNER GROCER\nSUMA 50.00" if request.is_a?(Ai::Transport::Base::OcrRequest)

      answers.shift
    end

    Ai::Config.with(AiTestHelper.build_ai_config([ AiTestHelper.test_config.models.first, ocr ],
                                                 { extract_pdf: %w[openai/gpt-4.1-mini ocr/unlimited-ocr-2] })) do
      process(scan)

      assert_equal [ "ocr", BigDecimal("50") ], [ scan.reload.read_with, scan.linked_transaction.entry.amount ]
      assert_equal "ocr", ReceiptScan.last_passing_way(account: @account, model: "gpt-4.1-mini")

      requests.clear
      second = upload("rotated.jpg", "image/jpeg")
      process(nil)

      assert_equal [ "ocr", BigDecimal("50") ], [ second.reload.read_with, second.linked_transaction.entry.amount ]
    end

    assert_kind_of Ai::Transport::Base::OcrRequest, requests.first, "the next upload is transcribed first"
    readings = requests.reject { _1.is_a?(Ai::Transport::Base::OcrRequest) }
    assert readings.any?, "its transcript is read"
    assert_empty readings.flat_map(&:attachments), "and its photo isn't sent to the reader"
  end

  test "what the user changed on the placeholder while it was read is kept" do
    scan = upload("rotated.jpg", "image/jpeg")
    shopping = @family.categories.create!(name: "Shopping", color: "#000000")
    stub_ai(:scan_receipt) do
      entry = Entry.find(scan.linked_transaction.entry.id)
      entry.update!(name: "My lunch", amount: BigDecimal("42.00"))
      entry.lock_attr!(:name)
      entry.lock_attr!(:amount)
      transaction = entry.entryable
      transaction.update!(category: shopping, extra: transaction.extra.merge("exchange_rate" => "4.1"))
      transaction.lock_attr!(:category_id)
      receipt_ai_answer(date: @date.iso8601, line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])
    end

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_equal "My lunch", entry.name
    assert_equal BigDecimal("42.00"), entry.amount
    assert_equal @date, entry.date
    assert_equal shopping, entry.entryable.category
    assert_not entry.split_parent?
    assert_equal "4.1", entry.entryable.extra["exchange_rate"]
    assert_equal "Corner Grocer", entry.entryable.purchase.merchant
  end

  test "validation problems flag the scan but still fill the transaction" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "10.00", "Food & Drink") ])

    process(scan)

    assert scan.reload.needs_review?
    assert_includes scan.review_reasons.map { _1["reason"] }, "items_total_mismatch"
    assert_equal BigDecimal("50.00"), scan.linked_transaction.entry.amount
  end

  test "a second run over a finished scan changes nothing" do
    scan = upload("rotated.jpg", "image/jpeg")
    requests = stub_ai(:scan_receipt, returns: receipt_ai_answer(date: @date.iso8601, line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ]))

    process(scan)
    Ai::GenerationRun.enqueue(:scan_receipt, family: @family, ids: [ scan.id ])
    process(scan)

    assert_equal 1, requests.size

    assert_equal 2, scan.linked_transaction.entry.child_entries.count
    assert scan.reload.completed?
  end

  test "calls the AI model outside a database transaction" do
    scan = upload("rotated.jpg", "image/jpeg")
    baseline = ActiveRecord::Base.connection.open_transactions
    open_during_call = nil
    stub_ai(:scan_receipt) do
      open_during_call = ActiveRecord::Base.connection.open_transactions
      receipt_ai_answer(date: @date.iso8601)
    end

    process(scan)

    assert_equal baseline, open_during_call
  end

  test "a placeholder deleted before it was read takes its receipt with it, and the run ends quietly" do
    scan = upload("rotated.jpg", "image/jpeg")
    requests = stub_extraction
    scan.linked_transaction.entry.destroy!

    assert_nothing_raised { process(scan) }

    assert_not ReceiptScan.exists?(scan.id)
    assert_empty requests
    assert_not Ai::GenerationRun.exists?(family: @family, feature: "scan_receipt")
  end

  test "an error after extraction marks the scan failed instead of raising" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    Purchase::CategoryAllocator.any_instance.stubs(:groups).raises(StandardError, "boom")

    assert_difference -> { DebugLogEntry.count }, 1 do
      assert_nothing_raised { process(scan) }
    end

    assert scan.reload.failed?
    assert_equal "StandardError", scan.error, "an exception's own text can carry SQL or values"
    assert_no_match "boom", DebugLogEntry.where(source: "ReceiptScan::Processor").last.message
  end

  test "an error after the scan was flagged still marks it failed" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "10.00", "Food & Drink") ])
    ReceiptScan::Matcher.any_instance.stubs(:result).raises(StandardError, "boom")

    assert_nothing_raised { process(scan) }

    assert scan.reload.failed?
    assert_equal "StandardError", scan.error
    assert_equal [ "read_failed" ], scan.review_reasons.map { _1["reason"] }, "the apply that raised left no flags of its own"
  end

  test "an error after merging into a bank transaction still marks the scan failed" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder = scan.linked_transaction
    blob_ids = placeholder.attachments.map(&:blob_id)
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    linked_when_raised = nil
    Purchase::CategoryAllocator.any_instance.stubs(:groups).with do
      linked_when_raised = ReceiptScan.find(scan.id).purchase.transaction_id
      true
    end.raises(StandardError, "boom")

    assert_nothing_raised { process(scan) }

    assert_equal bank.entryable.id, linked_when_raised, "the receipt was merged before the error"
    assert scan.reload.failed?
    assert_equal placeholder, scan.linked_transaction
    assert Entry.exists?(placeholder.entry.id)
    assert_equal blob_ids, placeholder.reload.attachments.map(&:blob_id)
    bank_transaction = bank.entryable.reload
    assert_empty bank_transaction.attachments
    assert_nil bank_transaction.purchase
  end

  test "a receipt's purchase is matched from the upload on, so payment matching passes it by" do
    scan = upload("rotated.jpg", "image/jpeg")
    assert scan.purchase.matched?

    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    process(scan)

    assert scan.reload.purchase.matched?
    assert_not_includes Purchase.to_match, scan.purchase
  end

  test "a receipt for a payment an order email holds stays on its own transaction for the user to check" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    order = purchases(:allegro_awaiting)
    order.update!(linked_transaction: bank.entryable, status: :matched)
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])

    process(scan)

    assert_not scan.reload.processing?
    assert_not_equal bank.entryable, scan.linked_transaction
    assert_equal bank.entryable, order.reload.linked_transaction
    assert_includes scan.review_reasons, { "reason" => "possible_duplicates", "entry_ids" => [ bank.id ] }
  end

  test "an unreadable currency keeps the account currency" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(currency: "ZL")

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_equal [ BigDecimal("0"), "USD" ], [ entry.amount, entry.currency ], "a total with no known currency isn't put under the account's"
    assert_equal BigDecimal("50.00"), scan.purchase.total
    assert_includes scan.review_reasons.map { _1["reason"] }, "unknown_currency"
  end

  test "a currency read with no total leaves the placeholder's amount and currency as a pair" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_ai(:scan_receipt, returns: receipt_ai_answer(date: @date.iso8601, total: nil, currency: "EUR", line_items: []))

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_equal [ BigDecimal("0"), "USD" ], [ entry.amount, entry.currency ]
    assert_includes scan.review_reasons.map { _1["reason"] }, "missing_total"
  end

  test "a reading with a negative discount is flagged and not split" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(total: "12.00", line_items: [ item("Cheese", "5.00", "Food & Drink").merge("discount" => -2),
                                                  item("Soap", "5.00", "Household") ])

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_includes scan.review_reasons.map { _1["reason"] }, "negative_discount"
    assert_equal BigDecimal("12.00"), entry.amount
    assert_not entry.split_parent?
    assert_nil entry.entryable.category
  end


  test "a refund completes on its own transaction with no blocking problem" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(total: "-30.00", line_items: [ item("Returned mug", "-30.00", "Household") ])

    process(scan)

    assert scan.reload.completed?
    assert_equal BigDecimal("-30.00"), scan.linked_transaction.entry.amount
    assert_equal @household, scan.linked_transaction.category
  end

  test "a placeholder amount the user set keeps its currency when the receipt reads another" do
    scan = upload("rotated.jpg", "image/jpeg")
    entry = scan.linked_transaction.entry
    entry.update!(amount: BigDecimal("42.00"))
    entry.lock_attr!(:amount)
    stub_extraction(total: "50.00", currency: "EUR", line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])

    process(scan)

    assert_equal [ BigDecimal("42.00"), "USD" ], [ entry.reload.amount, entry.currency ]
    assert_not entry.split_parent?, "a total in another currency doesn't split the user's amount"
  end

  test "a bank entry deleted after it was matched leaves the receipt on its own transaction" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    ReceiptScan::Matcher.any_instance.stubs(:result).returns(ReceiptScan::Matcher::Result.new(kind: :single, entries: [ bank ]))
    bank.destroy!

    process(scan)

    assert scan.reload.completed?
    assert_equal BigDecimal("50.00"), scan.linked_transaction.entry.amount
  end

  test "a bank entry moved out of the date window after it was matched isn't merged into" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("rotated.jpg", "image/jpeg")
    placeholder = scan.linked_transaction
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])
    ReceiptScan::Matcher.any_instance.stubs(:result).returns(ReceiptScan::Matcher::Result.new(kind: :single, entries: [ bank ]))
    Entry.find(bank.id).update_column(:date, @date - 10.days)

    process(scan)

    assert_equal placeholder, scan.reload.linked_transaction
    assert_nil bank.entryable.reload.purchase
  end

  test "a receipt for a payment the user already split joins it and keeps their parts" do
    bank = Entry.create!(account: @account, name: "CARD CORNER GROCER", date: @date, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    bank.split!([ { name: "Food", amount: BigDecimal("40.00"), category_id: @food.id },
                  { name: "Soap", amount: BigDecimal("10.00"), category_id: @household.id } ])
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])

    process(scan)

    assert_equal bank.entryable, scan.reload.linked_transaction
    assert_equal [ BigDecimal("10.00"), BigDecimal("40.00") ], bank.reload.child_entries.map(&:amount).sort
  end

  test "a reading with a page left unread is applied but flagged for review" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])   # reads text only, no OCR
    DocumentFile::TextLayer.stubs(:pages).returns([ "CORNER GROCER\nSUMA 50.00", "" ])   # page 2 is a scan
    DocumentFile::PageImages.stubs(:page_count).returns(2)
    scan = upload("receipt.pdf", "application/pdf")
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])

    process(scan)

    assert scan.reload.needs_review?
    assert_equal [ "incomplete_reading" ], scan.review_reasons.map { _1["reason"] }
    assert_nil ReceiptScan.last_passing_way(account: @account, model: "qwen3-8b")
  end

  test "a reading with a page left unread isn't matched to a bank entry of the same amount" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])   # reads text only, no OCR
    DocumentFile::TextLayer.stubs(:pages).returns([ "CORNER GROCER\nSUBTOTAL 50.00", "" ])   # page 2 is a scan
    DocumentFile::PageImages.stubs(:page_count).returns(2)
    bank = Entry.create!(account: @account, name: "CARD OTHER SHOP", date: @date, currency: "USD",
                         amount: BigDecimal("50.00"), entryable: Transaction.new)
    scan = upload("receipt.pdf", "application/pdf")
    placeholder = scan.linked_transaction
    stub_extraction(line_items: [ item("Cheese", "50.00", "Food & Drink") ])

    process(scan)

    assert_equal placeholder, scan.reload.linked_transaction
    assert Entry.exists?(placeholder.entry.id)
    assert_equal BigDecimal("50.00"), placeholder.entry.reload.amount
    assert_nil bank.entryable.reload.purchase
    assert_equal [ "incomplete_reading" ], scan.review_reasons.map { _1["reason"] }
  end

  test "a date Entry can't hold stays in the receipt's details only" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(date: "1990-05-01", line_items: [ item("Cheese", "50.00", "Food & Drink") ])

    process(scan)

    assert scan.reload.needs_review?
    assert_equal Date.current, scan.linked_transaction.entry.date
    assert_equal Date.new(1990, 5, 1), scan.purchase.ordered_on
    assert_includes scan.review_reasons.map { _1["reason"] }, "missing_date", "the upload's date isn't matched on"
  end

  test "a total too large for an entry is no total: the amount is left for the user" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_ai(:scan_receipt, returns: receipt_ai_answer(date: @date.iso8601, total: 1_000_000_000_000_000, line_items: []))

    process(scan)

    assert scan.reload.needs_review?
    assert_includes scan.review_reasons.map { _1["reason"] }, "missing_total"
    assert_equal 0, scan.linked_transaction.entry.amount
  end

  test "a reading with a page left unread is flagged as such even when its lines don't add up" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])   # reads text only, no OCR
    DocumentFile::TextLayer.stubs(:pages).returns([ "CORNER GROCER\nSUMA 50.00", "" ])   # page 2 is a scan
    DocumentFile::PageImages.stubs(:page_count).returns(2)
    scan = upload("receipt.pdf", "application/pdf")
    stub_extraction(line_items: [ item("Cheese", "30.00", "Food & Drink") ])

    process(scan)

    assert_equal %w[incomplete_reading items_total_mismatch], scan.reload.review_reasons.map { _1["reason"] }.sort
  end

  test "a reading with a page left unread isn't split, so a bank import can't claim it" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])   # reads text only, no OCR
    DocumentFile::TextLayer.stubs(:pages).returns([ "CORNER GROCER\nSUMA 50.00", "" ])   # page 2 is a scan
    DocumentFile::PageImages.stubs(:page_count).returns(2)
    scan = upload("receipt.pdf", "application/pdf")
    stub_extraction(line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_not entry.split_parent?
    assert_not entry.user_modified?
    assert_equal BigDecimal("50.00"), entry.amount
    assert_equal %w[incomplete_reading split_after_review], scan.review_reasons.map { _1["reason"] }
    assert_equal %w[incomplete_reading split_after_review], entry.entryable.receipt_scan.review_reasons.map { _1["reason"] },
                 "the transaction carries the reason a bank import reads before claiming it"
  end

  test "a receipt with no date that reads as several categories says why it isn't split" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(date: nil, line_items: [ item("Cheese", "30.00", "Food & Drink"), item("Soap", "20.00", "Household") ])

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_not entry.split_parent?
    assert_includes scan.review_reasons.map { _1["reason"] }, "split_after_review"
  end

  test "parts too large for an entry leave the receipt unsplit" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_extraction(total: 1000, line_items: [ item("Cheese", "100.00", "Food & Drink"),
                                               { "name" => "Refund", "quantity" => 1, "amount" => -99.99999999999, "discount" => 0, "category_name" => "Household" } ])

    process(scan)

    entry = scan.reload.linked_transaction.entry
    assert_equal BigDecimal("1000"), entry.amount
    assert_not entry.split_parent?
    assert_includes scan.review_reasons.map { _1["reason"] }, "items_total_mismatch"
  end

  test "a receipt dated the family's today isn't in the future when the server's day is behind" do
    @family.update!(timezone: "Pacific/Kiritimati")   # UTC+14
    travel_to Time.utc(2026, 12, 15, 12) do
      scan = upload("rotated.jpg", "image/jpeg")
      assert_equal Date.new(2026, 12, 16), scan.linked_transaction.entry.date, "the placeholder is dated the family's today"
      stub_extraction(date: "2026-12-16", line_items: [ item("Cheese", "50.00", "Food & Drink") ])

      process(scan)

      assert_not_includes scan.reload.review_reasons.map { _1["reason"] }, "future_date"
    end
  end

  test "a file no route can read leaves its transaction no longer named as processing" do
    use_no_ai
    scan = upload("rotated.jpg", "image/jpeg")

    process(scan)

    assert scan.reload.needs_review?
    assert_equal I18n.t("receipt_scans.failed_name"), scan.linked_transaction.entry.name
  end

  test "a provider's error text isn't stored or logged, only its class and status" do
    scan = upload("rotated.jpg", "image/jpeg")
    stub_ai(:scan_receipt, raises: Ai::Error::Unauthorized.new("rejected request: CORNER GROCER card 1234", status: 401))

    process(scan)

    assert scan.reload.failed?
    assert_equal "Ai::Error::Unauthorized, HTTP 401", scan.error
    log = DebugLogEntry.where(source: "ReceiptScan::Processor").last
    assert_no_match "CORNER GROCER", log.message
  end

  private
    def uploaded(name, content_type)
      Rack::Test::UploadedFile.new(file_fixture("receipts/#{name}"), content_type)
    end

    # The storage keys of the files uploaded while the block runs.
    def stored_keys
      keys = []
      subscriber = ActiveSupport::Notifications.subscribe("service_upload.active_storage") { |*, payload| keys << payload[:key] }
      yield
      keys
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    def upload(name, content_type)
      ReceiptScan.create_from_upload!(family: @family, user: @user, account: @account, uploads: [ uploaded(name, content_type) ])
    end

    def item(name, amount, category_name)
      { "name" => name, "quantity" => 1, "amount" => amount.to_f, "discount" => 0, "category_name" => category_name }
    end

    def stub_extraction(**overrides)
      overrides[:total] = overrides[:total].to_f if overrides[:total]
      stub_ai(:scan_receipt, returns: receipt_ai_answer(**{ date: @date.iso8601, line_items: [] }.merge(overrides)))
    end

    # Runs the scan's queued run, as the worker would.
    def process(_scan)
      perform_enqueued_jobs(only: Ai::GenerationJob)
    end
end
