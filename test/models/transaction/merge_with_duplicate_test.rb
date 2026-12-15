require "test_helper"

class Transaction::MergeWithDuplicateTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include ActiveJob::TestHelper

  setup do
    @account = accounts(:depository)
    @family  = @account.family

    @category_a = categories(:food_and_drink)
    @category_b = categories(:income)

    # Pending entry — simulates a bank-synced pending transaction
    @pending_entry = create_transaction(
      account:     @account,
      name:        "Starbucks Pending",
      date:        3.days.ago.to_date,
      amount:      10,
      currency:    "USD",
      external_id: "enable_banking_PDNG123",
      source:      "enable_banking",
      category:    @category_a
    )
    @pending_entry.transaction.update!(
      extra: { "enable_banking" => { "pending" => true } }
    )

    # Posted (booked) entry — the canonical settled transaction from the bank
    @posted_entry = create_transaction(
      account:  @account,
      name:     "STARBUCKS CORP",
      date:     1.day.ago.to_date,
      amount:   10,
      currency: "USD",
      external_id: "enable_banking_BOOK456",
      source:      "enable_banking"
    )

    # Wire up the duplicate suggestion on the pending transaction
    @pending_entry.transaction.update!(
      extra: @pending_entry.transaction.extra.merge(
        "potential_posted_match" => {
          "entry_id"      => @posted_entry.id,
          "reason"        => "fuzzy_amount_match",
          "posted_amount" => "10.0",
          "confidence"    => "medium",
          "detected_at"   => Date.current.to_s,
          "dismissed"     => false
        }
      )
    )
  end

  test "a receipt on the pending transaction moves to the posted one with its scan" do
    pending_tx = @pending_entry.transaction
    scan = ReceiptScan.create!(family: @family, user: users(:family_admin), account: @account, status: :completed, linked_transaction: pending_tx)
    pending_tx.update!(extra: pending_tx.extra.merge("receipt" => { "scan_id" => scan.id, "merchant" => "Starbucks" }))

    pending_tx.merge_with_duplicate!

    posted_tx = @posted_entry.transaction.reload
    assert_equal "Starbucks", posted_tx.extra.dig("receipt", "merchant")
    assert_equal posted_tx, scan.reload.linked_transaction
  end

  test "the receipt, the merge record and the category reach the posted transaction in one save" do
    pending_tx = @pending_entry.transaction
    ReceiptScan.create!(family: @family, user: users(:family_admin), account: @account, status: :completed, linked_transaction: pending_tx)
    pending_tx.update!(extra: pending_tx.extra.merge("receipt" => { "merchant" => "Starbucks" }))
    posted_tx = @posted_entry.transaction
    updates = []
    callback = ->(*, payload) { updates << payload[:sql] if payload[:sql].start_with?('UPDATE "transactions"') }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      assert pending_tx.merge_with_duplicate!
    end

    assert_equal 1, updates.size, "the posted transaction should be saved once"
    posted_tx.reload
    assert_equal "Starbucks", posted_tx.extra.dig("receipt", "merchant")
    assert_equal "enable_banking_PDNG123", posted_tx.extra["manual_merge"].last["merged_from_external_id"]
    assert_equal @category_a, posted_tx.category
  end

  test "a pending split part is not offered a posted entry nor merged into one" do
    @pending_entry.split!([ { name: "Coffee", amount: 6, category_id: nil }, { name: "Cake", amount: 4, category_id: nil } ])
    @pending_entry.sync_split_parts_pending!
    part = @pending_entry.child_entries.find_by!(name: "Coffee")
    part_tx = part.transaction
    assert part_tx.pending?
    part_tx.update!(extra: part_tx.extra.merge("potential_posted_match" => { "entry_id" => @posted_entry.id, "dismissed" => false }))

    assert_empty part_tx.pending_duplicate_candidates
    assert_no_difference "Entry.count" do
      assert_not part_tx.merge_with_duplicate!
    end
  end

  test "a receipt still being read is not a merge target and isn't offered as one" do
    @posted_entry.transaction.update!(extra: { "receipt" => { "status" => "processing" } })

    assert_no_difference "Entry.count" do
      assert_not @pending_entry.transaction.merge_with_duplicate!
    end
    assert_not_includes @pending_entry.transaction.pending_duplicate_candidates, @posted_entry
  end

  test "a split pending entry is not merged, so its parts are kept" do
    parts = @pending_entry.split!([ { name: "Coffee", amount: 6, category_id: nil }, { name: "Cake", amount: 4, category_id: nil } ])

    assert_no_difference "Entry.count" do
      assert_not @pending_entry.transaction.merge_with_duplicate!
    end

    assert_equal parts.map(&:id).sort, @pending_entry.reload.child_entries.pluck(:id).sort
  end

  test "a purchase linked to the pending transaction moves to the posted one" do
    purchase = purchases(:allegro_awaiting)
    purchase.update!(linked_transaction: @pending_entry.transaction, status: :matched)

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal @posted_entry.transaction, purchase.reload.linked_transaction
    assert purchase.matched?
  end

  test "a purchase already on the posted transaction keeps it" do
    kept = purchases(:allegro_awaiting)
    kept.update!(linked_transaction: @posted_entry.transaction, status: :matched)
    moved = purchases(:allegro_matched)
    moved.update!(linked_transaction: @pending_entry.transaction, status: :matched)

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal @posted_entry.transaction, kept.reload.linked_transaction
    assert_nil moved.reload.linked_transaction
  end

  test "a purchase moved to the posted transaction keeps its receipt files there" do
    purchase = purchases(:allegro_awaiting)
    purchase.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")
    purchase.update!(linked_transaction: @pending_entry.transaction, status: :matched)
    @pending_entry.transaction.attachments.attach(purchase.receipt_files.blobs)

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal [ "receipt.jpg" ], @posted_entry.transaction.reload.attachments.map { _1.filename.to_s }
  end

  test "a purchase released by the merge takes its receipt files off the posted transaction" do
    purchases(:allegro_awaiting).update!(linked_transaction: @posted_entry.transaction, status: :matched)
    released = purchases(:allegro_matched)
    released.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")
    released.update!(linked_transaction: @pending_entry.transaction, status: :matched)
    pending_tx = @pending_entry.transaction
    pending_tx.attachments.attach(released.receipt_files.blobs)
    pending_tx.attachments.attach(io: StringIO.new("note"), filename: "note.pdf", content_type: "application/pdf")

    pending_tx.merge_with_duplicate!

    assert_equal [ "note.pdf" ], @posted_entry.transaction.reload.attachments.map { _1.filename.to_s }
    assert_equal 1, released.reload.receipt_files.count
  end

  test "a pending and a posted transaction that both have a receipt are not merged" do
    pending_tx = @pending_entry.transaction
    pending_scan = ReceiptScan.create!(family: @family, user: users(:family_admin), account: @account, status: :completed, linked_transaction: pending_tx)
    pending_tx.update!(extra: pending_tx.extra.merge("receipt" => { "scan_id" => pending_scan.id, "merchant" => "Pending receipt" }))
    posted_tx = @posted_entry.transaction
    posted_scan = ReceiptScan.create!(family: @family, user: users(:family_admin), account: @account, status: :completed, linked_transaction: posted_tx)
    posted_tx.update!(extra: { "receipt" => { "scan_id" => posted_scan.id, "merchant" => "Posted receipt" } })

    assert_no_difference [ "Entry.count", "ReceiptScan.count" ] do
      assert_not pending_tx.merge_with_duplicate!
    end

    assert_equal pending_tx, pending_scan.reload.linked_transaction
    assert_equal "Posted receipt", posted_tx.reload.extra.dig("receipt", "merchant")
  end

  test "destroys the pending entry on successful merge" do
    pending_id = @pending_entry.id
    assert_difference "Entry.count", -1 do
      @pending_entry.transaction.merge_with_duplicate!
    end
    assert_nil Entry.find_by(id: pending_id)
  end

  test "records merged_from_external_id on the surviving posted transaction" do
    @pending_entry.transaction.merge_with_duplicate!

    posted_tx = @posted_entry.transaction.reload
    assert_equal "enable_banking_PDNG123", posted_tx.extra.dig("manual_merge", 0, "merged_from_external_id")
  end

  test "records merged_from_entry_id and source in manual_merge metadata" do
    pending_id = @pending_entry.id
    @pending_entry.transaction.merge_with_duplicate!

    merge_meta = @posted_entry.transaction.reload.extra["manual_merge"].first
    assert_equal pending_id, merge_meta["merged_from_entry_id"]
    assert_equal "enable_banking", merge_meta["source"]
    assert merge_meta["merged_at"].present?
  end

  test "appends to existing manual_merge array preserving prior merged IDs" do
    # Seed a prior merge record directly so the posted entry already has one ID
    prior_ext_id = "enable_banking_PDNG_PRIOR"
    @posted_entry.transaction.update!(
      extra: {
        "manual_merge" => [
          { "merged_from_external_id" => prior_ext_id, "merged_at" => 1.day.ago.iso8601, "source" => "enable_banking" }
        ]
      }
    )

    @pending_entry.transaction.merge_with_duplicate!

    records = @posted_entry.transaction.reload.extra["manual_merge"]
    assert_equal 2, records.size
    assert_includes records.map { |r| r["merged_from_external_id"] }, prior_ext_id
    assert_includes records.map { |r| r["merged_from_external_id"] }, "enable_banking_PDNG123"
  end

  test "migrates legacy single-object manual_merge to array on second merge" do
    # Simulate an existing record written in the old single-Hash format
    @posted_entry.transaction.update!(
      extra: {
        "manual_merge" => {
          "merged_from_external_id" => "enable_banking_LEGACY",
          "merged_at"               => 1.day.ago.iso8601,
          "source"                  => "enable_banking"
        }
      }
    )

    @pending_entry.transaction.merge_with_duplicate!

    records = @posted_entry.transaction.reload.extra["manual_merge"]
    assert_kind_of Array, records
    assert_equal 2, records.size
    assert_includes records.map { |r| r["merged_from_external_id"] }, "enable_banking_LEGACY"
    assert_includes records.map { |r| r["merged_from_external_id"] }, "enable_banking_PDNG123"
  end

  test "inherits date from pending entry onto posted entry" do
    original_posted_date = @posted_entry.date
    pending_date = @pending_entry.date
    refute_equal original_posted_date, pending_date

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal pending_date, @posted_entry.reload.date
  end

  test "inherits category from pending entry onto posted entry" do
    assert_nil @posted_entry.transaction.category_id

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal @category_a.id, @posted_entry.transaction.reload.category_id
  end

  test "overwrites existing category on posted entry with pending category" do
    @posted_entry.transaction.update!(category: @category_b)

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal @category_a.id, @posted_entry.transaction.reload.category_id
  end

  test "does not inherit name from pending — booked name is canonical" do
    @pending_entry.transaction.merge_with_duplicate!

    assert_equal "STARBUCKS CORP", @posted_entry.reload.name
  end

  test "marks the posted entry as user_modified to prevent future sync overwrites" do
    refute @posted_entry.user_modified?

    @pending_entry.transaction.merge_with_duplicate!

    assert @posted_entry.reload.user_modified?
  end

  test "returns true on success" do
    result = @pending_entry.transaction.merge_with_duplicate!
    assert_equal true, result
  end

  test "returns false when no potential duplicate is set" do
    @pending_entry.transaction.update!(extra: {})
    result = @pending_entry.transaction.merge_with_duplicate!
    assert_equal false, result
  end

  test "returns false when the suggested posted entry no longer exists" do
    @posted_entry.destroy!
    result = @pending_entry.transaction.merge_with_duplicate!
    assert_equal false, result
  end

  test "returns false and does not destroy pending entry when posted entry is on a different account" do
    other_account = accounts(:credit_card)
    @posted_entry.update!(account: other_account)

    result = nil
    assert_no_difference "Entry.count" do
      result = @pending_entry.transaction.merge_with_duplicate!
    end
    assert_equal false, result
  end

  test "does not update date or category when posted entry is already user_modified" do
    # Give posted entry a category so we can assert it was preserved (avoids nil==nil comparison)
    @posted_entry.transaction.update!(category: @category_b)
    original_date     = @posted_entry.reload.date
    original_category = @posted_entry.transaction.reload.category_id
    @posted_entry.mark_user_modified!

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal original_date,     @posted_entry.reload.date
    assert_equal original_category, @posted_entry.transaction.reload.category_id
  end

  test "still records merge metadata even when posted entry is already user_modified" do
    @posted_entry.mark_user_modified!

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal "enable_banking_PDNG123",
                 @posted_entry.transaction.reload.extra.dig("manual_merge", 0, "merged_from_external_id")
  end

  test "is idempotent when pending entry is already destroyed (concurrent merge)" do
    @pending_entry.destroy!

    result = nil
    assert_no_difference "Entry.count" do
      result = @pending_entry.transaction.merge_with_duplicate!
    end
    assert_equal true, result
  end

  test "skips storing merge metadata when pending entry has no external_id" do
    @pending_entry.update!(external_id: nil)

    @pending_entry.transaction.merge_with_duplicate!

    merge_meta = @posted_entry.transaction.reload.extra&.dig("manual_merge")
    assert_nil merge_meta
  end

  # The purchases of both transactions come first, as linking, unlinking and a family transfer
  # lock a purchase before its transaction.
  test "locks each transaction before its entry, the order a provider import takes them in" do
    statements = []
    callback = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("FOR UPDATE") }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { @pending_entry.transaction.merge_with_duplicate! }

    tables = statements.map { _1[/FROM "(\w+)"/, 1] }
    assert_equal %w[purchases transactions entries transactions entries], tables.first(5)
    assert_includes statements.first, 'ORDER BY "purchases"."id"'
  end

  test "does not merge a pending entry a sync booked after it was loaded" do
    pending_tx = @pending_entry.transaction
    Transaction.where(id: pending_tx.id).update_all(extra: pending_tx.extra.merge("enable_banking" => { "pending" => false }))

    assert_no_difference "Entry.count" do
      assert_not pending_tx.merge_with_duplicate!
    end
  end

  test "offers no posted entry to a split pending entry, nor one with a receipt to a pending receipt" do
    receipt_posted = create_transaction(account: @account, name: "Receipt", date: 1.day.ago.to_date, amount: 10, currency: "USD",
                                        entryable: Transaction.new(extra: { "receipt" => { "status" => "completed" } }))
    pending_tx = @pending_entry.transaction
    pending_tx.update!(extra: pending_tx.extra.merge("receipt" => { "status" => "completed" }))

    candidates = pending_tx.pending_duplicate_candidates
    assert_includes candidates, @posted_entry
    assert_not_includes candidates, receipt_posted

    @pending_entry.split!([ { name: "Coffee", amount: 6, category_id: nil }, { name: "Cake", amount: 4, category_id: nil } ])

    assert_empty pending_tx.reload.pending_duplicate_candidates
  end

  # --- C-1: concurrent deletion of posted entry ---

  test "returns false when posted entry is deleted between check and lock" do
    # Simulate the race: posted_entry exists at find_by time but is gone at lock! time.
    # Use a stub rather than dup so id and account_id are real values — dup gives id: nil.
    ghost = stub(account_id: @posted_entry.account_id, id: @posted_entry.id, entryable_id: @posted_entry.entryable_id, entryable: nil)
    ghost.stubs(:lock!).raises(ActiveRecord::RecordNotFound)
    @pending_entry.transaction.stubs(:potential_duplicate_entry).returns(ghost)

    result = nil
    assert_no_difference "Entry.count" do
      result = @pending_entry.transaction.merge_with_duplicate!
    end
    assert_equal false, result
  end

  # --- cascade: delegated_type dependent: :destroy removes the Transaction too ---

  test "destroys the pending Transaction record on successful merge" do
    assert_difference "Transaction.count", -1 do
      @pending_entry.transaction.merge_with_duplicate!
    end
  end

  # --- dismiss_duplicate_suggestion! ---

  test "dismiss_duplicate_suggestion! sets dismissed flag on the match" do
    @pending_entry.transaction.dismiss_duplicate_suggestion!
    assert_equal true, @pending_entry.transaction.reload.extra.dig("potential_posted_match", "dismissed")
  end

  test "dismiss_duplicate_suggestion! makes has_potential_duplicate? return false" do
    @pending_entry.transaction.dismiss_duplicate_suggestion!
    assert_not @pending_entry.transaction.reload.has_potential_duplicate?
  end

  test "dismiss_duplicate_suggestion! returns false when no suggestion is present" do
    @pending_entry.transaction.update!(extra: {})
    assert_equal false, @pending_entry.transaction.dismiss_duplicate_suggestion!
  end

  test "merge_with_duplicate! returns false when suggestion has been dismissed" do
    @pending_entry.transaction.dismiss_duplicate_suggestion!
    assert_equal false, @pending_entry.transaction.reload.merge_with_duplicate!
  end

  # --- clear_duplicate_suggestion! ---

  test "clear_duplicate_suggestion! removes potential_posted_match key entirely" do
    @pending_entry.transaction.clear_duplicate_suggestion!
    assert_nil @pending_entry.transaction.reload.extra["potential_posted_match"]
  end

  test "clear_duplicate_suggestion! returns false when no suggestion is present" do
    @pending_entry.transaction.update!(extra: {})
    assert_equal false, @pending_entry.transaction.clear_duplicate_suggestion!
  end

  # --- pending_duplicate_candidates ---

  test "pending_duplicate_candidates returns posted transactions from the same account" do
    candidates = @pending_entry.transaction.pending_duplicate_candidates
    assert_includes candidates, @posted_entry
  end

  test "pending_duplicate_candidates excludes the pending entry itself" do
    candidates = @pending_entry.transaction.pending_duplicate_candidates
    assert_not_includes candidates, @pending_entry
  end

  test "pending_duplicate_candidates excludes transactions from other accounts" do
    other_entry = create_transaction(account: accounts(:credit_card), amount: 10, currency: "USD")
    candidates = @pending_entry.transaction.pending_duplicate_candidates
    assert_not_includes candidates, other_entry
  end

  test "pending_duplicate_candidates returns Entry.none when transaction is not pending" do
    @pending_entry.transaction.update!(extra: {})
    assert_equal [], @pending_entry.transaction.pending_duplicate_candidates.to_a
  end

  test "moves the pending transaction's attachments to the posted transaction" do
    pending_tx = @pending_entry.transaction
    pending_tx.attachments.attach(io: StringIO.new("receipt"), filename: "receipt.pdf", content_type: "application/pdf")
    blob = pending_tx.attachments.first.blob

    perform_enqueued_jobs do
      assert pending_tx.merge_with_duplicate!
    end

    posted_tx = @posted_entry.transaction.reload
    assert_equal [ blob.id ], posted_tx.attachments.map(&:blob_id)
    assert ActiveStorage::Blob.exists?(blob.id), "the receipt must not be purged with the pending entry"
    assert_equal "receipt", posted_tx.attachments.first.download
  end

  test "adds the pending transaction's tags to the posted transaction" do
    shared = @family.tags.create!(name: "Shared")
    reimbursable = @family.tags.create!(name: "Reimbursable")
    @pending_entry.transaction.tags << [ shared, reimbursable ]
    @posted_entry.transaction.tags << shared

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal %w[Reimbursable Shared], @posted_entry.transaction.reload.tags.map(&:name).sort
  end

  test "keeps the pending entry's notes on the posted entry" do
    @pending_entry.update!(notes: "Lunch with client")

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal "Lunch with client", @posted_entry.reload.notes
  end

  test "appends the pending entry's notes to existing notes on the posted entry" do
    @pending_entry.update!(notes: "Lunch with client")
    @posted_entry.update!(notes: "Booked")

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal "Booked\n\nLunch with client", @posted_entry.reload.notes
  end

  test "appends a pending note that is only a substring of the posted note" do
    @pending_entry.update!(notes: "Order 123")
    @posted_entry.update!(notes: "Order 1234")

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal "Order 1234\n\nOrder 123", @posted_entry.reload.notes
  end

  test "does not repeat a pending note already merged into the posted note" do
    @pending_entry.update!(notes: "Lunch with client")
    @posted_entry.update!(notes: "Booked\n\nLunch with client")

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal "Booked\n\nLunch with client", @posted_entry.reload.notes
  end

  test "does not repeat a multi-paragraph pending note identical to the posted note" do
    @pending_entry.update!(notes: "Lunch with client\n\nPaid by card")
    @posted_entry.update!(notes: "Lunch with client\n\nPaid by card")

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal "Lunch with client\n\nPaid by card", @posted_entry.reload.notes
  end

  test "does not repeat a multi-paragraph pending note already merged into the posted note" do
    @pending_entry.update!(notes: "Lunch with client\n\nPaid by card")
    @posted_entry.update!(notes: "Booked\n\nLunch with client\n\nPaid by card")

    @pending_entry.transaction.merge_with_duplicate!

    assert_equal "Booked\n\nLunch with client\n\nPaid by card", @posted_entry.reload.notes
  end

  test "keeps one attachment when both transactions have the same blob" do
    pending_tx = @pending_entry.transaction
    posted_tx = @posted_entry.transaction
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new("receipt"), filename: "receipt.pdf", content_type: "application/pdf")
    pending_tx.attachments.attach(blob)
    posted_tx.attachments.attach(blob)

    assert pending_tx.merge_with_duplicate!

    assert_equal [ blob.id ], posted_tx.reload.attachments.map(&:blob_id)
  end

  test "refuses a merge that would leave more than the attachment limit" do
    pending_tx = @pending_entry.transaction
    posted_tx = @posted_entry.transaction
    6.times { |i| posted_tx.attachments.attach(io: StringIO.new("posted #{i}"), filename: "posted#{i}.pdf", content_type: "application/pdf") }
    5.times { |i| pending_tx.attachments.attach(io: StringIO.new("pending #{i}"), filename: "pending#{i}.pdf", content_type: "application/pdf") }

    assert_not pending_tx.merge_with_duplicate!

    assert Entry.exists?(@pending_entry.id), "the pending entry and its attachments must be kept"
    assert_equal 5, pending_tx.reload.attachments.count
    assert_equal 6, posted_tx.reload.attachments.count
  end

  test "keeps attachments, tags and notes when the posted entry is protected from sync" do
    pending_tx = @pending_entry.transaction
    pending_tx.attachments.attach(io: StringIO.new("receipt"), filename: "receipt.pdf", content_type: "application/pdf")
    blob = pending_tx.attachments.first.blob
    reimbursable = @family.tags.create!(name: "Reimbursable")
    pending_tx.tags << reimbursable
    @pending_entry.update!(notes: "Lunch with client")
    @posted_entry.mark_user_modified!

    perform_enqueued_jobs do
      assert pending_tx.merge_with_duplicate!
    end

    posted_tx = @posted_entry.transaction.reload
    assert_equal [ blob.id ], posted_tx.attachments.map(&:blob_id)
    assert_includes posted_tx.tags, reimbursable
    assert_equal "Lunch with client", @posted_entry.reload.notes
  end
end
