require "test_helper"

class EntrySplitTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @entry = create_transaction(
      amount: 100,
      name: "Grocery Store",
      account: accounts(:depository),
      category: categories(:food_and_drink)
    )
  end

  test "split! creates child entries with correct amounts and marks parent excluded" do
    splits = [
      { name: "Groceries", amount: 70, category_id: categories(:food_and_drink).id },
      { name: "Household", amount: 30, category_id: nil }
    ]

    children = @entry.split!(splits)

    assert_equal 2, children.size
    assert_equal 70, children.first.amount
    assert_equal 30, children.last.amount
    assert @entry.reload.excluded?
    assert @entry.split_parent?
  end

  test "split! gives each part the parent's activity label" do
    @entry.transaction.update!(investment_activity_label: "Dividend")

    children = @entry.split!([
      { name: "Net", amount: 70 },
      { name: "Withholding", amount: 30 }
    ])

    assert_equal %w[Dividend Dividend], children.map { |child| child.transaction.investment_activity_label }
  end

  test "split! leaves the parts unlabelled when the parent has no activity label" do
    children = @entry.split!([
      { name: "Groceries", amount: 70 },
      { name: "Household", amount: 30 }
    ])

    assert children.all? { |child| child.transaction.investment_activity_label.nil? }
  end

  test "split! locks only the fields a split sets when asked to" do
    merchant = @entry.account.family.merchants.create!(name: "Lock merchant", type: "FamilyMerchant")
    splits = [
      { name: "Groceries", amount: 70, category_id: categories(:food_and_drink).id, merchant_id: merchant.id },
      { name: "Household", amount: 30, category_id: nil }
    ]

    locked, unlocked = @entry.split!(splits, lock_attributes: true).map(&:transaction)

    assert_equal %w[category_id merchant_id], locked.locked_attributes.keys.sort
    assert_empty unlocked.locked_attributes
  end

  test "split! locks nothing by default" do
    children = @entry.split!([
      { name: "Groceries", amount: 70, category_id: categories(:food_and_drink).id },
      { name: "Household", amount: 30, category_id: nil }
    ])

    assert children.all? { |child| child.transaction.locked_attributes.empty? }
  end

  test "split! supports a per-split merchant override, falling back to the parent's merchant" do
    parent_merchant = @entry.account.family.merchants.create!(name: "Parent merchant", type: "FamilyMerchant")
    split_merchant = @entry.account.family.merchants.create!(name: "Split merchant", type: "FamilyMerchant")
    @entry.transaction.update!(merchant: parent_merchant)

    splits = [
      { name: "Groceries", amount: 70, merchant_id: split_merchant.id },
      { name: "Household", amount: 30 }
    ]

    children = @entry.split!(splits)

    assert_equal split_merchant.id, children.first.transaction.merchant_id
    assert_equal parent_merchant.id, children.last.transaction.merchant_id
  end

  test "split! supports per-split tags" do
    tag_one = @entry.account.family.tags.create!(name: "Tag one")
    tag_two = @entry.account.family.tags.create!(name: "Tag two")

    splits = [
      { name: "Groceries", amount: 70, tag_ids: [ tag_one.id, tag_two.id ] },
      { name: "Household", amount: 30 }
    ]

    children = @entry.split!(splits)

    assert_equal [ tag_one, tag_two ].sort_by(&:id), children.first.transaction.tags.sort_by(&:id)
    assert_equal [], children.last.transaction.tags
  end

  test "split! rejects when amounts don't sum to parent" do
    splits = [
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 30, category_id: nil }
    ]

    assert_raises(ActiveRecord::RecordInvalid) do
      @entry.split!(splits)
    end
  end

  test "split! allows mixed positive and negative amounts that sum to parent" do
    splits = [
      { name: "Main expense", amount: 130, category_id: nil },
      { name: "Refund", amount: -30, category_id: nil }
    ]

    children = @entry.split!(splits)

    assert_equal 2, children.size
    assert_equal 130, children.first.amount
    assert_equal(-30, children.last.amount)
  end

  test "cannot split transfers" do
    transfer = create_transfer(
      from_account: accounts(:depository),
      to_account: accounts(:credit_card),
      amount: 100
    )
    outflow_transaction = transfer.outflow_transaction

    refute outflow_transaction.splittable?
  end

  test "cannot split already-split parent" do
    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    refute @entry.entryable.splittable?
  end

  test "cannot split child entry" do
    children = @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    refute children.first.entryable.splittable?
  end

  test "unsplit! removes children and restores parent" do
    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    assert @entry.reload.excluded?
    assert_equal 2, @entry.child_entries.count

    @entry.unsplit!

    refute @entry.reload.excluded?
    assert_equal 0, @entry.child_entries.count
  end

  test "parent deletion cascades to children" do
    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    child_ids = @entry.child_entries.pluck(:id)

    @entry.destroy!

    assert_empty Entry.where(id: child_ids)
  end

  test "individual child deletion is blocked" do
    children = @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    refute children.first.destroy
    assert children.first.persisted?
  end

  test "split parent cannot be un-excluded" do
    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    @entry.reload
    @entry.excluded = false
    refute @entry.valid?
    assert_includes @entry.errors[:excluded], "cannot be toggled off for a split transaction"
  end

  test "excluding_split_parents scope excludes parents with children" do
    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    scope = Entry.excluding_split_parents.where(account: accounts(:depository))
    refute_includes scope.pluck(:id), @entry.id
    assert_includes scope.pluck(:id), @entry.child_entries.first.id
  end

  test "children inherit parent's account, date, and currency" do
    children = @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    children.each do |child|
      assert_equal @entry.account_id, child.account_id
      assert_equal @entry.date, child.date
      assert_equal @entry.currency, child.currency
    end
  end

  test "split_parent? returns true when entry has children" do
    refute @entry.split_parent?

    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    assert @entry.split_parent?
  end

  test "split_child? returns true for child entries" do
    children = @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    assert children.first.split_child?
    refute @entry.split_child?
  end

  test "split! creates child entries with excluded: true when specified" do
    splits = [
      { name: "Part 1", amount: 50, category_id: nil, excluded: true },
      { name: "Part 2", amount: 50, category_id: nil, excluded: false }
    ]

    children = @entry.split!(splits)

    assert_equal 2, children.size
    assert children.first.excluded?
    refute children.last.excluded?
  end

  test "split! properly casts excluded from string values" do
    splits = [
      { name: "Part 1", amount: 50, category_id: nil, excluded: "true" },
      { name: "Part 2", amount: 50, category_id: nil, excluded: "false" }
    ]

    children = @entry.split!(splits)

    assert children.first.excluded?
    refute children.last.excluded?
  end

  test "excluded split children are excluded from balance calculations" do
    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil, excluded: true },
      { name: "Part 2", amount: 50, category_id: nil, excluded: false }
    ])

    # Parent is always excluded for splits
    assert @entry.reload.excluded?

    # Excluded child should be filtered out by where(excluded: false)
    excluded_child = @entry.child_entries.find { |c| c.name == "Part 1" }
    non_excluded_child = @entry.child_entries.find { |c| c.name == "Part 2" }

    assert excluded_child.excluded?
    refute non_excluded_child.excluded?

    # where(excluded: false) should only include the non-excluded child
    visible_entries = Entry.where(id: @entry.child_entries.map(&:id)).where(excluded: false)
    assert_includes visible_entries.pluck(:id), non_excluded_child.id
    refute_includes visible_entries.pluck(:id), excluded_child.id
  end

  test "split_once! splits an entry that is not yet split" do
    assert @entry.split_once!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])
    assert_equal 2, @entry.reload.child_entries.count
  end

  test "split_once! skips an entry another caller split in the meantime" do
    stale = Entry.find(@entry.id)
    @entry.split!([ { name: "First", amount: 50 }, { name: "Run", amount: 50 } ])

    assert_not stale.split_once!([ { name: "Second", amount: 100 } ])
    assert_equal %w[First Run], @entry.reload.child_entries.order(:name).pluck(:name)
  end

  test "split_once! skips an entry excluded in the meantime" do
    stale = Entry.find(@entry.id)
    Entry.where(id: @entry.id).update_all(excluded: true)

    assert_not stale.split_once!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])
    assert_not @entry.reload.split_parent?
  end

  test "split_once! skips a transaction that became pending in the meantime" do
    stale = Entry.find(@entry.id)
    Transaction.where(id: @entry.entryable_id).update_all(extra: { "plaid" => { "pending" => true } })
    assert Transaction.find(@entry.entryable_id).pending?, "fixture must read as pending"

    assert_not stale.split_once!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])
    assert_not @entry.reload.split_parent?
  end

  test "split_once! skips a transaction that became a transfer in the meantime" do
    stale = Entry.find(@entry.id)
    Transaction.where(id: @entry.entryable_id).update_all(kind: "funds_movement")
    assert Transaction.find(@entry.entryable_id).transfer?, "fixture must read as a transfer"

    assert_not stale.split_once!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])
    assert_not @entry.reload.split_parent?
  end

  test "resplit! replaces the children of a split" do
    @entry.split!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])

    assert @entry.resplit!([ { name: "C", amount: 30 }, { name: "D", amount: 70 } ])
    assert_equal %w[C D], @entry.reload.child_entries.order(:name).pluck(:name)
    assert @entry.excluded?
  end

  test "resplit! does not resurrect a split another caller removed" do
    @entry.split!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])
    stale = Entry.find(@entry.id)
    @entry.unsplit!

    assert_not stale.resplit!([ { name: "C", amount: 30 }, { name: "D", amount: 70 } ])
    assert_not @entry.reload.split_parent?
    assert_not @entry.excluded?
  end

  test "unsplit_once! unsplits once and then reports nothing to do" do
    @entry.split!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])
    stale = Entry.find(@entry.id)

    assert @entry.unsplit_once!
    assert_not stale.unsplit_once!
    assert_not @entry.reload.split_parent?
  end

  test "unsplit_once! refuses while a part is a confirmed transfer leg" do
    part = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    link_split_part_to_loan(part)

    assert_raises(Entry::SplitPartTransferredError) { @entry.unsplit_once! }
    assert @entry.reload.split_parent?
    assert part.reload.transaction.transfer.present?
  end

  test "resplit! refuses while a part is a confirmed transfer leg" do
    part = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    link_split_part_to_loan(part)

    assert_raises(Entry::SplitPartTransferredError) do
      @entry.resplit!([ { name: "C", amount: 30 }, { name: "D", amount: 70 } ])
    end
    assert_equal %w[Interest Principal], @entry.reload.child_entries.order(:name).pluck(:name)
  end

  test "unsplit_once! refuses while a part is the receiving leg of a confirmed transfer" do
    income = create_transaction(amount: -100, name: "Refund", account: accounts(:depository))
    part = income.split!([ { name: "A", amount: -60 }, { name: "B", amount: -40 } ]).first
    savings_entry = create_transaction(account: accounts(:investment), amount: 60, name: "Transfer out")
    Transfer.create!(inflow_transaction: part.transaction, outflow_transaction: savings_entry.transaction, status: "confirmed", amount: 60)

    assert_raises(Entry::SplitPartTransferredError) { income.unsplit_once! }
    assert income.reload.split_parent?
  end

  test "a pending transfer suggestion on a part does not block unsplitting" do
    part = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    link_split_part_to_loan(part, status: "pending")

    assert @entry.unsplit_once!
    assert_not @entry.reload.split_parent?
  end

  test "deleting a split is refused while a part is a confirmed transfer leg" do
    part = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    transfer = link_split_part_to_loan(part)

    assert_raises(Entry::SplitPartTransferredError) { @entry.destroy_unless_split_part_transferred! }
    assert Entry.exists?(@entry.id)
    assert Transfer.exists?(transfer.id)
  end

  test "deleting a split with only a pending transfer suggestion on a part removes it" do
    part = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    link_split_part_to_loan(part, status: "pending")

    @entry.destroy_unless_split_part_transferred!

    assert_not Entry.exists?(@entry.id)
    assert_not Entry.exists?(part.id)
  end

  test "resplit! keeps a kept part's label, notes and attachment by id" do
    removed, kept = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    give_part_state(removed, label: "Dividend", notes: "first note")
    give_part_state(kept, label: "Interest", notes: "second note")
    kept_blob_id = kept.transaction.attachments.first.blob_id
    removed_attachment_ids = removed.transaction.attachments.pluck(:id)

    assert @entry.resplit!([ { id: kept.id, name: "Renamed", amount: 100 } ])

    assert_equal [ kept.id ], @entry.reload.child_entries.pluck(:id)
    kept.reload
    assert_equal "Renamed", kept.name
    assert_equal 100, kept.amount
    assert_equal "Interest", kept.transaction.investment_activity_label
    assert_equal "second note", kept.notes
    assert_equal [ kept_blob_id ], kept.transaction.attachments.pluck(:blob_id)
    assert_not Entry.exists?(removed.id)
    assert_not ActiveStorage::Attachment.exists?(id: removed_attachment_ids)
  end

  test "resplit! leaves a kept part's locks alone" do
    part, other = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    locked_at = 1.day.ago.iso8601
    part.transaction.update!(locked_attributes: { "category_id" => locked_at })
    part.update!(locked_attributes: { "name" => locked_at })

    assert @entry.resplit!([
      { id: part.id, name: "Part 1", amount: 60 },
      { id: other.id, name: "Part 2", amount: 40 }
    ])

    part.reload
    assert_equal({ "category_id" => locked_at }, part.transaction.locked_attributes)
    assert_equal({ "name" => locked_at }, part.locked_attributes)
  end

  test "resplit! by id refuses while a kept part is a confirmed transfer leg" do
    part, other = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ])
    transfer = link_split_part_to_loan(part)

    assert_raises(Entry::SplitPartTransferredError) do
      @entry.resplit!([ { id: part.id, name: "Principal", amount: 50 }, { id: other.id, name: "Interest", amount: 50 } ])
    end
    assert_equal 60, part.reload.amount
    assert_equal(-60, transfer.inflow_transaction.entry.reload.amount)
  end

  test "resplit! by id refuses to remove a confirmed transfer leg" do
    part, other = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ])
    transfer = link_split_part_to_loan(part)

    assert_raises(Entry::SplitPartTransferredError) do
      @entry.resplit!([ { id: other.id, name: "Interest", amount: 100 } ])
    end
    assert Entry.exists?(part.id)
    assert Transfer.exists?(transfer.id)
    assert_equal 40, other.reload.amount
  end

  test "resplit! by id changes nothing when a kept row fails validation after a removal" do
    part, removed = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])

    assert_raises(ActiveRecord::RecordInvalid) do
      @entry.resplit!([ { id: part.id, name: "", amount: 100 } ])
    end
    assert_equal [ part.id, removed.id ].sort, @entry.reload.child_entries.pluck(:id).sort
    assert_equal "Part 1", part.reload.name
  end

  # With unequal amounts it could never be confirmed, and an export holding it
  # could not be restored.
  test "resplit! by id removes a pending match on either side only when its part's amount changes" do
    { 100 => 1, -100 => -1 }.each do |total, sign|
      parent = create_transaction(amount: total, name: "Payment", account: accounts(:depository))
      part, other = parent.split!([ { name: "Principal", amount: 60 * sign }, { name: "Interest", amount: 40 * sign } ])
      match = create_transaction(amount: -60 * sign, name: "Other leg", account: accounts(:investment))
      outflow, inflow = [ part, match ].sort_by { |entry| -entry.amount }
      transfer = Transfer.create!(inflow_transaction: inflow.transaction, outflow_transaction: outflow.transaction, status: "pending", amount: 60)

      assert parent.resplit!([ { id: part.id, name: "Renamed", amount: 60 * sign }, { id: other.id, name: "Interest", amount: 40 * sign } ])
      assert transfer.reload.pending?

      assert_no_difference -> { RejectedTransfer.count } do
        assert parent.resplit!([ { id: part.id, name: "Renamed", amount: 50 * sign }, { id: other.id, name: "Interest", amount: 50 * sign } ])
      end
      assert_not Transfer.exists?(transfer.id)
      assert_equal [ 50 * sign, -60 * sign ], [ part.reload.amount, match.reload.amount ]
    end
  end

  # Legs in two currencies stay valid at any amounts, so nothing else would stop
  # a match guessed at 60 from being confirmed at 5.
  test "resplit! by id removes a pending match in another currency when its part's amount changes" do
    part, other = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ])
    received = create_transaction(amount: -55, currency: "EUR", name: "Received", account: accounts(:investment))
    transfer = Transfer.create!(inflow_transaction: received.transaction, outflow_transaction: part.transaction, status: "pending", amount: 60)

    assert @entry.resplit!([ { id: part.id, name: "Principal", amount: 5 }, { id: other.id, name: "Interest", amount: 95 } ])
    assert_not Transfer.exists?(transfer.id)
  end

  test "confirm! re-reads legs an edit changed after they were loaded" do
    part, other = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ])
    transfer = Transfer.find(link_split_part_to_loan(part, status: "pending").id)
    assert_equal 60, transfer.outflow_transaction.entry.amount
    assert_equal(-60, transfer.inflow_transaction.entry.amount)

    Entry.find(part.id).update!(amount: 50)

    assert_raises(ActiveRecord::RecordInvalid) { transfer.confirm! }
    assert transfer.reload.pending?
    assert_equal "standard", part.transaction.reload.kind
  end

  test "confirm! re-reads a receiving leg an edit changed after it was loaded" do
    income = create_transaction(amount: -100, name: "Refund", account: accounts(:depository))
    part, other = income.split!([ { name: "A", amount: -60 }, { name: "B", amount: -40 } ])
    savings_entry = create_transaction(account: accounts(:investment), amount: 60, name: "Transfer out")
    created = Transfer.create!(inflow_transaction: part.transaction, outflow_transaction: savings_entry.transaction, status: "pending", amount: 60)
    transfer = Transfer.find(created.id)
    assert_equal(-60, transfer.inflow_transaction.entry.amount)

    Entry.find(part.id).update!(amount: -50)

    assert_raises(ActiveRecord::RecordInvalid) { transfer.confirm! }
    assert transfer.reload.pending?
  end

  test "resplit! refuses a part id from another split and changes nothing" do
    part, other = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    stranger = create_transaction(amount: 100, name: "Elsewhere", account: accounts(:depository))
    foreign = stranger.split!([ { name: "X", amount: 50 }, { name: "Y", amount: 50 } ]).first

    assert_raises(Entry::SplitPartsChangedError) do
      @entry.resplit!([ { id: part.id, name: "Part 1", amount: 60 }, { id: foreign.id, name: "Stolen", amount: 40 } ])
    end
    assert_equal [ part.id, other.id ].sort, @entry.reload.child_entries.pluck(:id).sort
    assert_equal "X", foreign.reload.name
    assert_equal stranger.id, foreign.parent_entry_id
  end

  test "resplit! refuses the same part id on two rows" do
    part, other = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])

    assert_raises(Entry::SplitPartsChangedError) do
      @entry.resplit!([ { id: part.id, name: "Part 1", amount: 50 }, { id: part.id, name: "Again", amount: 50 } ])
    end
    assert_equal [ part.id, other.id ].sort, @entry.reload.child_entries.pluck(:id).sort
    assert_equal 60, part.reload.amount
  end

  test "resplit! by id still requires the parts to sum to the parent" do
    part, other = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])

    assert_raises(ActiveRecord::RecordInvalid) do
      @entry.resplit!([ { id: part.id, name: "Part 1", amount: 70 }, { id: other.id, name: "Part 2", amount: 40 } ])
    end
    assert_equal [ 60, 40 ], [ part.reload.amount, other.reload.amount ]
  end

  test "resplit! by id creates a row with a blank id as a new part like split! does" do
    @entry.transaction.update!(investment_activity_label: "Dividend")
    reference = create_transaction(amount: 100, name: "Reference", account: accounts(:depository))
    reference.transaction.update!(investment_activity_label: "Dividend")
    expected_label = reference.split!([ { name: "R", amount: 100 } ]).first.transaction.investment_activity_label

    part, removed = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])

    assert @entry.resplit!([ { id: part.id, name: "Part 1", amount: 60 }, { id: "", name: "New", amount: 40 } ])

    new_part = @entry.reload.child_entries.find_by!(name: "New")
    assert_not_includes [ part.id, removed.id ], new_part.id
    assert_not Entry.exists?(removed.id)
    assert_equal [ expected_label ], [ new_part.transaction.investment_activity_label ]
    assert_equal [ part.id, new_part.id ], @entry.child_entries.in_split_order.pluck(:id)
  end

  test "resplit! by id keeps a kept part's exclusion when the row doesn't set it" do
    part, other = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    part.update!(excluded: true)

    assert @entry.resplit!([
      { id: part.id, name: "Part 1", amount: 60, excluded: nil },
      { id: other.id, name: "Part 2", amount: 40, excluded: "true" }
    ])

    assert part.reload.excluded?
    assert other.reload.excluded?
  end

  test "resplit! by id updates a kept part's category, merchant and tags" do
    part, other = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    merchant = @entry.account.family.merchants.create!(name: "Kept merchant", type: "FamilyMerchant")

    assert @entry.resplit!([
      { id: part.id, name: "Part 1", amount: 60, category_id: categories(:food_and_drink).id, merchant_id: merchant.id, tag_ids: [ tags(:one).id ] },
      { id: other.id, name: "Part 2", amount: 40 }
    ])

    txn = part.reload.transaction
    assert_equal categories(:food_and_drink).id, txn.category_id
    assert_equal merchant.id, txn.merchant_id
    assert_equal [ tags(:one).id ], txn.tag_ids
    assert_empty txn.locked_attributes
  end

  test "resplit! by id moves the family's entries cache version on a tag-only change" do
    part, other = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    family = @entry.account.family
    before = family.entries_cache_version

    travel 1.second do
      assert @entry.resplit!([ { id: part.id, name: "Part 1", amount: 60, tag_ids: [ tags(:one).id ] }, { id: other.id, name: "Part 2", amount: 40 } ])
    end

    assert_equal [ tags(:one).id ], part.reload.transaction.tag_ids
    assert_not_equal before, family.entries_cache_version
  end

  test "resplit! by id moves a tag-filtered search's totals cache key on a tag-only change" do
    part, other = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    search = -> { Transaction::Search.new(@entry.account.family, filters: { "tags" => [ tags(:one).name ] }) }
    key_before = search.call.cache_key_base

    travel 1.second do
      assert_difference -> { search.call.transactions_scope.count }, 1 do
        @entry.resplit!([ { id: part.id, name: "Part 1", amount: 60, tag_ids: [ tags(:one).id ] }, { id: other.id, name: "Part 2", amount: 40 } ])
      end
    end

    assert_not_equal key_before, search.call.cache_key_base
  end

  private
    def give_part_state(part, label:, notes:)
      part.transaction.update!(investment_activity_label: label)
      part.update!(notes: notes)
      part.transaction.attachments.attach(io: StringIO.new("receipt"), filename: "#{label}.pdf", content_type: "application/pdf")
    end
end
