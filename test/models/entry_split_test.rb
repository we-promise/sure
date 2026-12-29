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

  test "can split a pending transaction" do
    @entry.transaction.update!(extra: { "simplefin" => { "pending" => true } })

    assert @entry.transaction.pending?, "transaction should be pending"
    assert @entry.transaction.splittable?, "pending transactions should be splittable"

    children = @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    assert_equal 2, children.size
    assert @entry.reload.split_parent?
    assert @entry.transaction.pending?, "pending flag should still be set on the split parent"
  end

  test "split children inherit pending status from parent" do
    @entry.transaction.update!(extra: { "simplefin" => { "pending" => true } })

    children = @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    children.each do |child|
      assert child.entryable.pending?, "split child should inherit parent's pending status"
      assert_equal({ "simplefin" => { "pending" => true } }, child.entryable.extra)
    end
  end

  test "split children of non-pending parent are not pending" do
    refute @entry.transaction.pending?, "parent should not be pending"

    children = @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    children.each do |child|
      refute child.entryable.pending?, "split child of non-pending parent should not be pending"
      assert_equal({}, child.entryable.extra)
    end
  end

  test "split children of pending parent are excluded from analytics via excluding_pending" do
    @entry.transaction.update!(extra: { "simplefin" => { "pending" => true } })

    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    child_transaction_ids = @entry.child_entries.map(&:entryable_id)
    pending_children = Transaction.where(id: child_transaction_ids).excluding_pending

    assert_empty pending_children, "pending split children should be excluded by the excluding_pending scope"
  end

  test "split children inherit pending from plaid provider" do
    @entry.transaction.update!(extra: { "plaid" => { "pending" => true, "transaction_id" => "abc123" } })

    children = @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    children.each do |child|
      assert child.entryable.pending?, "split child should inherit plaid pending status"
      # Only the pending flag is copied, not provider-specific metadata like transaction_id
      assert_equal({ "plaid" => { "pending" => true } }, child.entryable.extra)
    end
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

  test "auto_exclude_stale_pending skips split-parent pending entries" do
    @entry.transaction.update!(extra: { "simplefin" => { "pending" => true } })
    @entry.update!(date: 10.days.ago.to_date)

    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])
    @entry.reload

    # split parent is already excluded: true; auto_exclude must not count it as "newly excluded"
    excluded_count = Entry.auto_exclude_stale_pending(account: accounts(:depository), days: 8)

    assert_equal 0, excluded_count, "split-parent pending entries should not be auto-excluded"
    assert @entry.split_parent?, "split structure must be intact"
    assert_equal 2, @entry.child_entries.count
  end

  test "reconcile_pending_duplicates skips split-parent pending entries" do
    @entry.transaction.update!(extra: { "simplefin" => { "pending" => true } })

    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])
    @entry.reload

    # Create a posted transaction that would otherwise match the pending split parent
    posted = create_transaction(
      amount: 100,
      name: "Grocery Store",
      account: accounts(:depository),
      date: Date.current
    )

    stats = Entry.reconcile_pending_duplicates(account: accounts(:depository))

    assert_equal 0, stats[:reconciled], "reconciler must skip split-parent pending entries"
    assert @entry.split_parent?, "split structure must remain intact"
    assert Entry.exists?(posted.id)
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

  test "excluding_split_children scope excludes split children but includes parent" do
    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])
    @entry.reload

    child_ids = @entry.child_entries.pluck(:id)
    scope = Entry.excluding_split_children.where(account: accounts(:depository))

    assert_includes scope.pluck(:id), @entry.id, "split parent should be included"
    child_ids.each do |id|
      refute_includes scope.pluck(:id), id, "split child should be excluded"
    end
  end

  test "excluded non-split entry is not splittable" do
    @entry.update!(excluded: true)
    refute @entry.transaction.splittable?, "excluded non-split entry must not be splittable"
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

  test "unless_pending_split yields a pending entry that is not split" do
    @entry.transaction.update!(extra: { "plaid" => { "pending" => true } })

    assert @entry.unless_pending_split(&:destroy!)
    assert_not Entry.exists?(@entry.id)
  end

  test "unless_pending_split skips a pending entry split in the meantime" do
    @entry.transaction.update!(extra: { "plaid" => { "pending" => true } })
    stale = Entry.find(@entry.id)
    @entry.split!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])

    assert_no_difference "Entry.count" do
      assert_not stale.unless_pending_split(&:destroy!)
    end
  end

  test "unless_pending_split skips an entry deleted in the meantime" do
    stale = Entry.find(@entry.id)
    @entry.destroy!

    assert_not stale.unless_pending_split { flunk "yielded a deleted entry" }
  end

  test "if_unsplit_pending skips an entry that was split and booked in the meantime" do
    @entry.transaction.update!(extra: { "plaid" => { "pending" => true } })
    assert @entry.if_unsplit_pending { true }

    stale = Entry.find(@entry.id)
    @entry.split!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])
    @entry.transaction.update!(extra: {})
    @entry.clear_split_parts_pending!

    assert_not stale.if_unsplit_pending { flunk "yielded a booked split" }
  end

  test "split_once! and resplit! keep the parts of a pending transaction pending" do
    @entry.transaction.update!(extra: { "plaid" => { "pending" => true } })

    assert @entry.split_once!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    assert @entry.reload.resplit!([ { name: "Part 1", amount: 30 }, { name: "Part 2", amount: 70 } ])

    parts = @entry.reload.child_entries
    assert_equal [ 30, 70 ], parts.map { |part| part.amount.to_i }.sort
    assert parts.all? { |part| part.entryable.pending? }
  end

  test "clearing the parts' pending flag touches their entries so cached rows expire" do
    @entry.transaction.update!(extra: { "plaid" => { "pending" => true } })
    part = @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ]).first
    part.update_columns(updated_at: 1.day.ago)

    @entry.reload.clear_split_parts_pending!

    assert_not part.reload.entryable.pending?
    assert_operator part.updated_at, :>, 1.minute.ago
  end

  test "reconcile_pending_duplicates counts a pending split as a rival for the same booking" do
    [ @entry, create_transaction(amount: 100, name: "Other", account: accounts(:depository)) ].each do |entry|
      entry.update!(source: "simplefin")
      entry.transaction.update!(extra: { "simplefin" => { "pending" => true } })
    end
    other = accounts(:depository).entries.find_by!(name: "Other")
    @entry.split!([ { name: "Part 1", amount: 60 }, { name: "Part 2", amount: 40 } ])
    create_transaction(amount: 100, name: "Booked", account: accounts(:depository), source: "simplefin")

    Entry.reconcile_pending_duplicates(account: accounts(:depository))

    assert_not other.reload.excluded?, "either pending could be the one that booked"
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

  test "deleting an unsplit entry locks its transfer, then its rows in the order imports do" do
    locks = []
    record_lock = ->(*, payload) { locks << $1 if payload[:sql] =~ /FROM "(transfers|transactions|entries)".*FOR UPDATE/ }

    ActiveSupport::Notifications.subscribed(record_lock, "sql.active_record") { @entry.destroy_unless_split_part_transferred! }

    assert_equal %w[transfers transactions entries], locks
    assert_not Entry.exists?(@entry.id)
  end

  test "deleting an entry a sync already removed is a no-op" do
    stale = Entry.find(@entry.id)
    @entry.destroy!

    assert stale.destroy_unless_split_part_transferred!.destroyed?
  end

  test "deleting a split with only a pending transfer suggestion on a part removes it" do
    part = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    link_split_part_to_loan(part, status: "pending")

    @entry.destroy_unless_split_part_transferred!

    assert_not Entry.exists?(@entry.id)
    assert_not Entry.exists?(part.id)
  end
end
