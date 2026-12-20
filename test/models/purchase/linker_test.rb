require "test_helper"

class Purchase::LinkerTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @food = categories(:food_and_drink)
    @household = @family.categories.create!(name: "Household", color: "#000000")
    @shopping = @family.categories.create!(name: "Shopping", color: "#000000")
    @purchase = purchases(:allegro_awaiting)
    @purchase.update!(total: BigDecimal("100.00"), currency: "USD", ordered_on: Date.current - 2.days)
    @purchase.items.create!(name: "Coffee", amount: 60, category: @food, position: 0)
    @purchase.items.create!(name: "Soap", amount: 40, category: @household, position: 1)
    @entry = create_transaction(account: accounts(:depository), amount: 100, date: Date.current - 1.day, name: "Allegro")
  end

  test "links the transaction and records the purchase on it" do
    @purchase.link!(@entry)

    @purchase.reload
    assert_equal "matched", @purchase.status
    assert_equal @entry.entryable, @purchase.linked_transaction
    assert_not_nil @purchase.matched_at
    assert_equal @purchase, @entry.reload.entryable.purchase
    assert_not @entry.entryable.extra.key?("purchase")
  end

  test "several category groups split the transaction" do
    @purchase.link!(@entry)

    children = @entry.reload.child_entries.order(:amount)
    assert_equal [ BigDecimal("40"), BigDecimal("60") ], children.map(&:amount)
    assert_equal [ @household, @food ], children.map { _1.entryable.category }
  end

  test "the split parts keep the transaction's tags" do
    @entry.entryable.update!(tags: [ tags(:one) ])

    @purchase.link!(@entry)

    children = @entry.reload.child_entries
    assert_equal 2, children.count
    children.each { assert_equal [ tags(:one) ], _1.entryable.tags.to_a }
  end

  # The entry can hold an amount finer than its currency; parts rounded to the currency can't add up to it.
  test "a total finer than the currency's smallest unit links without splitting" do
    @purchase.update!(total: BigDecimal("100.001"))
    entry = create_transaction(account: accounts(:depository), amount: BigDecimal("100.001"), date: Date.current - 1.day, name: "Allegro")

    @purchase.link!(entry)

    assert_equal "matched", @purchase.reload.status
    assert_not entry.reload.split_parent?
  end

  # Items that nearly cancel out scale each part far past the total.
  test "parts too large for an entry's amount link without splitting" do
    @purchase.items.delete_all
    @purchase.items.create!(name: "Misread", amount: BigDecimal("10000000000"), category: @food, position: 0)
    @purchase.items.create!(name: "Misread refund", amount: BigDecimal("-9999999999.9999"), category: @household, position: 1)

    @purchase.link!(@entry)

    assert_equal "matched", @purchase.reload.status
    assert_not @entry.reload.split_parent?
    assert_not @purchase.categories_held_back?
  end

  # A candidate is loaded before the purchase is locked; the bank or the user may change it meanwhile.
  test "an amount changed since the entry was loaded is checked as it is now" do
    entry = Entry.find(@entry.id)
    Entry.where(id: entry.id).update_all(amount: 120)

    @purchase.link!(entry, manual: true)

    assert_not entry.reload.split_parent?
    assert_equal [ { "reason" => "amount_differs", "entry_id" => entry.id } ], @purchase.reload.review_reasons
  end

  test "an automatic link to a payment whose amount changed since the matcher chose it is refused" do
    @purchase.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")
    entry = Entry.find(@entry.id)
    Entry.where(id: entry.id).update_all(amount: 120)

    assert_raises(Purchase::LinkError) { @purchase.link!(entry) }

    @purchase.reload
    assert_equal "awaiting_payment", @purchase.status
    assert_nil @purchase.transaction_id
    assert_empty @purchase.review_reasons
    assert_empty entry.entryable.attachments
  end

  test "an automatic link to a payment excluded since the matcher chose it is refused" do
    entry = Entry.find(@entry.id)
    Entry.where(id: entry.id).update_all(excluded: true)

    assert_raises(Purchase::LinkError) { @purchase.link!(entry) }
    assert_nil @purchase.reload.transaction_id
  end

  test "an automatic link to a payment moved out of the date window since the matcher chose it is refused" do
    entry = Entry.find(@entry.id)
    Entry.where(id: entry.id).update_all(date: @purchase.ordered_on - 1.day)

    assert_raises(Purchase::LinkError) { @purchase.link!(entry) }
    assert_nil @purchase.reload.transaction_id
  end

  test "a manual link to an excluded payment outside the date window still links" do
    Entry.where(id: @entry.id).update_all(excluded: true, date: @purchase.ordered_on - 10.days)

    @purchase.link!(Entry.find(@entry.id), manual: true)

    assert_equal "matched", @purchase.reload.status
  end

  test "a manual link is refused while the email is read or after it failed, and kept for a dismissed purchase" do
    %i[processing failed rejected].each do |status|
      @purchase.update!(status:)

      assert_raises(Purchase::LinkError) { @purchase.link!(@entry, manual: true) }
      assert_equal status.to_s, @purchase.reload.status
      assert_nil @purchase.transaction_id
    end

    @purchase.update!(status: :dismissed)
    @purchase.link!(@entry, manual: true)

    assert_equal "matched", @purchase.reload.status
  end

  test "a receipt's purchase is neither linked elsewhere nor unlinked" do
    scan = attach_receipt(create_transaction(account: accounts(:depository), amount: 100, name: "Corner Grocer"))

    assert_raises(Purchase::LinkError) { scan.purchase.link!(@entry, manual: true) }
    assert_not scan.purchase.unlink!
    assert_equal scan.linked_transaction, scan.purchase.reload.linked_transaction
  end

  test "linking locks the owner, the payment's account, transaction and entry before the purchase" do
    statements = []
    callback = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("FOR UPDATE") }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { @purchase.link!(@entry) }

    assert_equal %w[users accounts transactions entries purchases], statements.first(5).map { _1[/FROM "(\w+)"/, 1] }
  end

  test "apply_match! leaves a purchase to match when its payment changed before the link" do
    entry = Entry.find(@entry.id)
    Purchase::Matcher.any_instance.stubs(:result).returns(Purchase::Matcher::Result.new(kind: :single, entries: [ entry ]))
    Entry.where(id: entry.id).update_all(amount: 120)

    assert_equal :stale, @purchase.apply_match!
    assert_equal "awaiting_payment", @purchase.reload.status
    assert_nil @purchase.transaction_id
  end

  test "a category the user chose since the entry was loaded is left alone" do
    entry = Entry.find(@entry.id)
    entry.entryable
    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)

    @purchase.link!(entry)

    assert_equal @shopping, @entry.reload.entryable.category
    assert_not @entry.split_parent?
  end

  test "a currency with three decimals splits to its smallest unit" do
    @purchase.update!(total: BigDecimal("1.001"), currency: "KWD")
    @purchase.items.first.update!(amount: BigDecimal("0.5005"))
    @purchase.items.second.update!(amount: BigDecimal("0.5005"))
    entry = create_transaction(account: accounts(:depository), amount: BigDecimal("1.001"), currency: "KWD", date: Date.current - 1.day)

    @purchase.link!(entry)

    children = entry.reload.child_entries
    assert_equal 2, children.count
    assert_equal BigDecimal("1.001"), children.sum(:amount)
  end

  # BTC has eight decimals, an entry's amount four: parts finer than that would be rounded again on save.
  test "a currency with more decimals than an entry stores splits to the entry's scale" do
    @purchase.update!(total: BigDecimal("0.0003"), currency: "BTC")
    @purchase.items.first.update!(amount: BigDecimal("0.00015"))
    @purchase.items.second.update!(amount: BigDecimal("0.00015"))
    entry = create_transaction(account: accounts(:depository), amount: BigDecimal("0.0003"), currency: "BTC", date: Date.current - 1.day)

    @purchase.link!(entry)

    children = entry.reload.child_entries
    assert_equal 2, children.count
    assert_equal BigDecimal("0.0003"), children.sum(:amount)
  end

  test "one category group sets and locks the category, overriding a rule's category" do
    @purchase.items.where(name: "Soap").update_all(category_id: @food.id)
    @entry.entryable.enrich_attribute(:category_id, @shopping.id, source: "rule")

    @purchase.link!(@entry)

    transaction = @entry.reload.entryable
    assert_equal @food, transaction.category
    assert transaction.locked?(:category_id)
    assert_not @entry.split_parent?
  end

  test "a category the AI categorizer set and locked is replaced" do
    @purchase.items.where(name: "Soap").update_all(category_id: @food.id)
    @entry.entryable.enrich_attribute(:category_id, @shopping.id, source: "ai")
    @entry.entryable.lock_attr!(:category_id)

    @purchase.link!(@entry)

    assert_equal @food, @entry.reload.entryable.category
  end

  test "a category the user changed after the AI set it is left alone" do
    @entry.entryable.enrich_attribute(:category_id, @food.id, source: "ai")
    @entry.entryable.lock_attr!(:category_id)
    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)

    @purchase.link!(@entry)

    assert_equal @shopping, @entry.reload.entryable.category
    assert_not @entry.split_parent?
  end

  test "a category set from an earlier link can be set again after unlinking" do
    @purchase.items.where(name: "Soap").update_all(category_id: @food.id)
    @purchase.link!(@entry)
    @purchase.unlink!
    @purchase.update!(rejected_entry_ids: [])
    @purchase.items.update_all(category_id: @household.id)

    @purchase.link!(@entry.reload, manual: true)

    assert_equal @household, @entry.reload.entryable.category
  end

  test "a category the user set is left alone" do
    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)

    @purchase.link!(@entry)

    assert_equal @shopping, @entry.reload.entryable.category
    assert_not @entry.split_parent?
    assert_equal "matched", @purchase.reload.status
  end

  test "a category the user set is held back, and the order's categories can be applied on request" do
    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)
    @purchase.link!(@entry)
    assert @purchase.reload.categories_held_back?

    @purchase.apply_categories!(users(:family_admin))

    children = @entry.reload.child_entries.order(:amount)
    assert_equal [ @household, @food ], children.map { _1.entryable.category }
    assert_not @purchase.reload.categories_held_back?
  end

  test "an excluded payment isn't offered a split, and applying one is refused" do
    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)
    @purchase.link!(@entry)
    @entry.update!(excluded: true)

    assert_not @purchase.reload.categories_held_back?
    assert_raises(Purchase::LinkError) { @purchase.apply_categories!(users(:family_admin)) }
    assert_not @entry.reload.split_parent?
    assert_equal @shopping, @entry.entryable.category
    assert_equal "matched", @purchase.reload.status
  end

  test "applying categories to a payment split since they were offered is refused" do
    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)
    @purchase.link!(@entry)
    @entry.split_once!([ { name: "Part", amount: 70, category_id: @shopping.id }, { name: "Rest", amount: 30, category_id: @shopping.id } ])

    assert_raises(Purchase::LinkError) { @purchase.apply_categories!(users(:family_admin)) }
    assert_equal [ @shopping ], @entry.reload.child_entries.map { _1.entryable.category }.uniq
  end

  test "applying one category replaces the user's and locks it" do
    @purchase.items.where(name: "Soap").update_all(category_id: @food.id)
    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)
    @purchase.link!(@entry)

    @purchase.apply_categories!(users(:family_admin))

    transaction = @entry.reload.entryable
    assert_equal @food, transaction.category
    assert transaction.locked?(:category_id)
    assert_not @purchase.reload.categories_held_back?
  end

  test "applying categories locks the payment before checking its amount" do
    @purchase.items.where(name: "Soap").update_all(category_id: @food.id)
    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)
    @purchase.link!(@entry)
    statements = []
    locked_when_checked = nil
    Purchase::Linker.any_instance.expects(:mismatch_reason).with { locked_when_checked = statements.dup }.returns(nil)
    callback = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("FOR UPDATE") }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { @purchase.apply_categories!(users(:family_admin)) }

    assert_equal %w[transactions entries purchases], locked_when_checked.map { _1[/FROM "(\w+)"/, 1] }
    assert_equal @food, @entry.reload.entryable.category
  end

  test "nothing is held back when the user's category already is the order's" do
    @purchase.items.where(name: "Soap").update_all(category_id: @food.id)
    @entry.entryable.update!(category: @food)
    @entry.entryable.lock_attr!(:category_id)

    @purchase.link!(@entry)

    assert_not @purchase.reload.categories_held_back?
  end

  test "nothing is held back once the order's categories were applied, or for an unlinked purchase" do
    assert_not @purchase.categories_held_back?

    @purchase.link!(@entry)

    assert_not @purchase.reload.categories_held_back?
  end

  test "applying categories needs a linked transaction the user can change" do
    assert_raises(Purchase::LinkError) { @purchase.apply_categories!(users(:family_admin)) }

    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)
    @purchase.link!(@entry)
    Account.stubs(:annotatable_by).returns(Account.none)

    assert_raises(Purchase::LinkError) { @purchase.apply_categories!(users(:family_member)) }
    assert_equal @shopping, @entry.reload.entryable.category
  end

  test "linking moves the receipt files onto the transaction and unlinking takes them off" do
    @purchase.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")

    @purchase.link!(@entry)
    assert_equal [ "receipt.jpg" ], @entry.entryable.reload.attachments.map { _1.filename.to_s }

    @purchase.unlink!
    assert_empty @entry.entryable.reload.attachments
    assert_equal 1, @purchase.reload.receipt_files.count
  end

  test "the owner sees the receipt only while they can open the linked transaction's account" do
    owner = @purchase.user
    @purchase.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")
    assert_equal 1, @purchase.receipt_documents_for(owner).size

    @purchase.link!(@entry)
    Account.any_instance.stubs(:shared_with?).returns(false)

    assert_empty @purchase.reload.receipt_documents_for(owner)
  end

  test "a released purchase takes its receipt off its transaction only" do
    @purchase.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")
    @purchase.link!(@entry)
    other = create_transaction(account: accounts(:depository), amount: 100, date: Date.current, name: "Elsewhere")
    other.entryable.attachments.attach(@purchase.receipt_files.blobs)

    @purchase.release_transaction!

    assert_empty @entry.entryable.reload.attachments
    assert_equal 1, other.entryable.reload.attachments.count
    assert_equal 1, @purchase.reload.receipt_files.count
  end

  test "receipt files that would exceed the transaction's attachment limit stay on the purchase" do
    Transaction::MAX_ATTACHMENTS_PER_TRANSACTION.times do |index|
      @entry.entryable.attachments.attach(io: StringIO.new("x#{index}"), filename: "f#{index}.pdf", content_type: "application/pdf")
    end
    @purchase.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")

    @purchase.link!(@entry)

    assert_equal "matched", @purchase.reload.status
    assert_equal Transaction::MAX_ATTACHMENTS_PER_TRANSACTION, @entry.entryable.reload.attachments.count
    assert_includes @purchase.review_reasons.map { _1["reason"] }, "too_many_attachments"
  end

  test "a purchase already linked to another transaction can't be linked again" do
    @purchase.link!(@entry)
    other = create_transaction(account: accounts(:depository), amount: 100, date: Date.current, name: "Allegro again")

    assert_raises(Purchase::LinkError) { @purchase.link!(other, manual: true) }
    assert_equal @entry.entryable, @purchase.reload.linked_transaction
    assert_nil other.entryable.reload.purchase
  end

  test "an already split transaction is linked without changes" do
    @entry.split!([ { name: "A", amount: 50, category_id: nil }, { name: "B", amount: 50, category_id: nil } ])

    @purchase.link!(@entry)

    assert_equal [ BigDecimal("50"), BigDecimal("50") ], @entry.reload.child_entries.map(&:amount)
    assert_equal "matched", @purchase.reload.status
  end

  test "a manual link to a different amount links without categorizing and flags it" do
    other = create_transaction(account: accounts(:depository), amount: 120, date: Date.current, name: "Allegro")

    @purchase.link!(other, manual: true)

    assert_equal "matched", @purchase.reload.status
    assert_not other.reload.split_parent?
    assert_equal [ { "reason" => "amount_differs", "entry_id" => other.id } ], @purchase.review_reasons
  end

  test "linking an entry on an account the user cannot change raises" do
    @purchase.update!(user: users(:family_member))
    read_only = create_transaction(account: accounts(:credit_card), amount: 100, date: Date.current)

    assert_raises(Purchase::LinkError) { @purchase.link!(read_only, manual: true) }
    assert_nil @purchase.reload.transaction_id
  end

  test "an account shared for annotating only is categorized but never split" do
    account_shares(:depository_shared_with_member).update!(permission: "read_write")
    @purchase.update!(user: users(:family_member))

    @purchase.link!(@entry)

    assert_equal "matched", @purchase.reload.status
    assert_not @entry.reload.split_parent?

    @entry.entryable.update!(category: @shopping)
    @entry.entryable.lock_attr!(:category_id)
    assert_not @purchase.reload.categories_held_back?
    assert_raises(Purchase::LinkError) { @purchase.apply_categories!(users(:family_member)) }
    assert_not @entry.reload.split_parent?
  end

  test "a purchase moved to another family since it was loaded isn't linked to the old family's transaction" do
    Purchase.where(id: @purchase.id).update_all(family_id: families(:empty).id)

    assert_raises(Purchase::LinkError) { @purchase.link!(@entry) }
    assert_nil @purchase.reload.transaction_id
  end

  test "linking an entry another purchase already has raises" do
    purchases(:allegro_matched).update!(linked_transaction: @entry.entryable)

    assert_raises(Purchase::LinkError) { @purchase.link!(@entry, manual: true) }
  end

  test "unlink reopens the purchase and remembers the entry" do
    @purchase.link!(@entry)

    assert @purchase.unlink!

    @purchase.reload
    assert_equal "awaiting_payment", @purchase.status
    assert_nil @purchase.transaction_id
    assert_equal [ @entry.id ], @purchase.rejected_entry_ids
  end

  test "unlinking a purchase with nothing linked changes nothing" do
    %i[rejected failed dismissed].each do |status|
      @purchase.update!(status:, rejected_entry_ids: [])

      assert_equal false, @purchase.unlink!
      assert_equal status.to_s, @purchase.reload.status
      assert_empty @purchase.rejected_entry_ids
    end
  end

  test "dismiss stops matching" do
    @purchase.dismiss!

    assert_equal "dismissed", @purchase.reload.status
  end

  test "apply_match! records candidates when ambiguous and keeps an unmatched purchase unmatched" do
    second = create_transaction(account: accounts(:depository), amount: 100, date: Date.current, name: "Allegro")

    assert_equal :ambiguous, @purchase.apply_match!
    assert_equal "needs_matching", @purchase.reload.status
    assert_equal [ @entry.id, second.id ].sort, @purchase.match_candidate_entry_ids.sort

    @entry.destroy!
    second.destroy!
    @purchase.update!(status: :unmatched)
    assert_equal :none, @purchase.apply_match!
    assert_equal "unmatched", @purchase.reload.status
  end

  test "apply_match! moves a skipped purchase to unmatched" do
    @purchase.update!(payment_method: :installments)

    assert_equal :skipped, @purchase.apply_match!
    assert_equal "unmatched", @purchase.reload.status
  end
end
