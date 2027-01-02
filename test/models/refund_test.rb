require "test_helper"

class RefundTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @checking = accounts(:depository)
    @card = accounts(:credit_card)
    @clothing = @family.categories.create!(name: "Clothing")

    @purchase = create_transaction(account: @card, amount: 200, date: Date.new(2026, 11, 3), name: "Zalando", category: @clothing).transaction
  end

  test "links a refund to its purchase and gives it the purchase's category" do
    refund = refund_entry(80).transaction

    link = Refund.link!(refund: refund, purchase: @purchase)

    assert link.confirmed?
    assert refund.reload.refund?
    assert @purchase.reload.refunded?
    assert_equal @clothing, refund.category
  end

  test "replaces a category the user locked on the refund, since a linked refund takes its purchase's" do
    returns = @family.categories.create!(name: "Returns")
    refund = refund_entry(80).transaction
    refund.update!(category: returns)
    refund.lock_attr!(:category_id)

    Refund.link!(refund: refund, purchase: @purchase)

    assert_equal @purchase.category, refund.reload.category
    assert refund.category_set_on_refunded_purchase?
    assert_not refund.category_editable?
  end

  test "a linked refund follows its purchase's category, and is editable again once unlinked" do
    refund = refund_entry(80).transaction
    link = Refund.link!(refund: refund, purchase: @purchase)
    home = @family.categories.create!(name: "Home")

    @purchase.update!(category: home)
    assert_equal home, refund.reload.category

    @purchase.update!(category: nil)
    assert_nil refund.reload.category

    link.destroy!
    refund.reload
    assert_not refund.category_set_on_refunded_purchase?
    assert refund.category_editable?
  end

  test "a bulk category edit leaves a linked refund on its purchase's category" do
    refund = refund_entry(80)
    Refund.link!(refund: refund.transaction, purchase: @purchase)
    other = refund_entry(10)
    home = @family.categories.create!(name: "Home")

    Entry.where(id: [ refund.id, other.id ]).bulk_update!({ category_id: home.id, notes: "bulk" })

    assert_equal @clothing, refund.reload.transaction.category
    assert_equal "bulk", refund.notes
    assert_equal home, other.reload.transaction.category
  end

  test "linking copies the purchase's category as it is now, not as loaded" do
    home = @family.categories.create!(name: "Home")
    purchase = Transaction.find(@purchase.id)
    purchase.category # loaded as Clothing
    Transaction.where(id: @purchase.id).update_all(category_id: home.id)

    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: purchase)

    assert_equal home, refund.reload.category
  end

  test "the net cost shown counts only refunds that give money back now" do
    Refund.link!(refund: refund_entry(80).transaction, purchase: @purchase)
    excluded = refund_entry(30)
    Refund.link!(refund: excluded.transaction, purchase: @purchase)
    excluded.update!(excluded: true)

    travel_to Date.new(2026, 12, 20) do
      Refund.link!(refund: refund_entry(20, date: Date.new(2026, 12, 25)).transaction, purchase: @purchase)

      assert_equal Money.new(120, "USD"), @purchase.reload.net_cost
      assert_equal Money.new(70, "USD"), @purchase.refundable_remaining
    end
  end

  test "a linked refund is never uncategorized" do
    @purchase.update!(category: nil)
    refund = refund_entry(80)
    Refund.link!(refund: refund.transaction, purchase: @purchase)

    assert_not_includes Entry.uncategorized_transactions, refund
    search = Transaction::Search.new(@family, filters: { categories: [ Category::UNCATEGORIZED_FILTER_VALUE ] })
    assert_not_includes search.transactions_scope, refund.transaction
    assert_includes search.transactions_scope, @purchase
  end

  test "a purchase takes several partial refunds and reports its net cost" do
    Refund.link!(refund: refund_entry(80).transaction, purchase: @purchase)
    Refund.link!(refund: refund_entry(45, date: Date.new(2026, 12, 12)).transaction, purchase: @purchase)

    @purchase.reload
    assert_equal Money.new(125, "USD"), @purchase.refunded_amount
    assert_equal Money.new(75, "USD"), @purchase.net_cost
  end

  test "refunds can't add up to more than the purchase" do
    Refund.link!(refund: refund_entry(150).transaction, purchase: @purchase)

    link = Refund.new(inflow_transaction: refund_entry(60).transaction, outflow_transaction: @purchase.reload, status: "confirmed")

    assert_not link.valid?
    assert_includes link.errors[:base], "Only $50.00 of this purchase is left to refund"
  end

  test "pending suggestions on the purchase leave its refundable amount alone" do
    Refund.create!(inflow_transaction: refund_entry(150).transaction, outflow_transaction: @purchase, status: "pending")

    assert Refund.new(inflow_transaction: refund_entry(200).transaction, outflow_transaction: @purchase.reload, status: "confirmed").valid?
  end

  test "a refund can't be dated before its purchase" do
    link = Refund.new(inflow_transaction: refund_entry(80, date: Date.new(2026, 11, 1)).transaction, outflow_transaction: @purchase, status: "confirmed")

    assert_not link.valid?
    assert_includes link.errors[:base], "A refund can't be dated before its purchase"
  end

  test "the refund must be money coming in and the purchase money going out" do
    link = Refund.new(inflow_transaction: @purchase, outflow_transaction: refund_entry(80).transaction)

    assert_not link.valid?
    assert link.errors.of_kind?(:inflow_transaction, :not_an_inflow)
    assert link.errors.of_kind?(:outflow_transaction, :not_an_outflow)
  end

  test "a transfer leg, a split purchase, a pending or an excluded purchase can't be linked" do
    transfer_out = transactions(:transfer_out)
    split = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3))
    split.split!([ { name: "Shirt", amount: 60 }, { name: "Socks", amount: 40 } ])
    pending = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3))
    pending.transaction.update!(extra: { "plaid" => { "pending" => true } })
    excluded = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3), excluded: true)

    {
      transfer: transfer_out, split_parent: split.reload.transaction,
      pending: pending.transaction, excluded: excluded.transaction
    }.each do |reason, purchase|
      link = Refund.new(inflow_transaction: refund_entry(10, date: Date.new(2026, 12, 31)).transaction, outflow_transaction: purchase)

      assert_not link.valid?, "#{reason} purchase should not be linkable"
      assert link.errors.of_kind?(:outflow_transaction, reason), "expected #{reason}, got #{link.errors.details}"
    end
  end

  test "a part of a split purchase can be linked" do
    split = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3))
    shirt, = split.split!([ { name: "Shirt", amount: 60 }, { name: "Socks", amount: 40 } ])

    assert Refund.link!(refund: refund_entry(60).transaction, purchase: shirt.transaction).persisted?
  end

  test "the refund and the purchase must belong to one family" do
    other_family = families(:empty)
    other_account = other_family.accounts.create!(name: "Elsewhere", balance: 0, currency: "USD", accountable: Depository.new)

    link = Refund.new(inflow_transaction: refund_entry(80, account: other_account).transaction, outflow_transaction: @purchase)

    assert_not link.valid?
    assert_includes link.errors[:base], "The refund and the purchase must belong to the same family"
  end

  test "a refund in another currency counts at the rate on the refund's date" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 12, 3), rate: 1.1)

    link = Refund.link!(refund: refund_entry(100, currency: "EUR").transaction, purchase: @purchase)

    assert_not link.cap_unverified?
    assert_equal Money.new(110, "USD"), @purchase.reload.refunded_amount
  end

  test "a missing exchange rate allows the link but leaves the amounts unknown" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    link = Refund.link!(refund: refund_entry(100, currency: "EUR").transaction, purchase: @purchase)

    assert link.cap_unverified?
    assert_nil @purchase.reload.refunded_amount
    assert_nil @purchase.net_cost
  end

  test "deleting either side removes the link and the other side stands alone" do
    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: @purchase)

    assert_difference "Refund.count", -1 do
      @purchase.entry.destroy!
    end
    assert_not refund.reload.linked_refund?
    assert refund.refund?, "unlinked, it is still a refund"

    other = refund_entry(80).transaction
    purchase = create_transaction(account: @card, amount: 90, date: Date.new(2026, 11, 3)).transaction
    Refund.link!(refund: other, purchase: purchase)

    assert_difference "Refund.count", -1 do
      other.entry.destroy!
    end
    assert_not purchase.reload.refunded?
  end

  test "confirming a suggestion checks the rules again and copies the category" do
    refund = refund_entry(80).transaction
    link = Refund.create!(inflow_transaction: refund, outflow_transaction: @purchase, status: "pending")
    assert_nil refund.reload.category

    link.confirm!

    assert link.reload.confirmed?
    assert_equal @clothing, refund.reload.category
  end

  test "confirming fails when the purchase can no longer be linked" do
    link = Refund.create!(inflow_transaction: refund_entry(80).transaction, outflow_transaction: @purchase, status: "pending")
    @purchase.entry.update!(excluded: true)

    assert_raises(ActiveRecord::RecordInvalid) { link.reload.confirm! }
    assert link.reload.pending?
  end

  test "rejecting a suggestion remembers the pair" do
    refund = refund_entry(80).transaction
    link = Refund.create!(inflow_transaction: refund, outflow_transaction: @purchase, status: "pending")

    assert_difference [ "Refund.count" ], -1 do
      assert_difference "RejectedRefund.count", 1 do
        link.reject!
      end
    end
    assert RejectedRefund.exists?(inflow_transaction_id: refund.id, outflow_transaction_id: @purchase.id)
  end

  test "linking and unlinking move the family's entries cache version" do
    refund = refund_entry(80).transaction

    assert_changes -> { @family.reload.entries_cache_version } do
      travel 1.second do
        @link = Refund.link!(refund: refund, purchase: @purchase)
      end
    end

    assert_changes -> { @family.reload.entries_cache_version } do
      travel 2.seconds do
        @link.destroy!
      end
    end
  end

  test "a sync that changes the amount or date keeps the link" do
    refund = refund_entry(80).transaction
    link = Refund.link!(refund: refund, purchase: @purchase)

    @purchase.entry.update!(amount: 50, date: Date.new(2026, 12, 20))

    assert Refund.exists?(link.id)
    assert_equal Money.new(0, "USD"), @purchase.reload.net_cost
  end

  test "a sign flip on either side removes the link and logs why" do
    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: @purchase)

    assert_difference -> { Refund.count } => -1, -> { DebugLogEntry.where(category: "refunds").count } => 1 do
      refund.entry.update!(amount: 80)
    end

    other = refund_entry(30).transaction
    Refund.link!(refund: other, purchase: @purchase.reload)

    assert_difference "Refund.count", -1 do
      @purchase.entry.update!(amount: -200)
    end
  end

  test "a side that becomes a transfer leg loses its link" do
    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: @purchase)

    assert_difference "Refund.count", -1 do
      @purchase.update!(kind: "cc_payment")
    end
    assert_equal "became_transfer", DebugLogEntry.where(category: "refunds").last.metadata["reason"]
  end

  test "a linked transaction can't be split" do
    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: @purchase)

    assert_not @purchase.reload.splittable?
    assert_not refund.reload.splittable?
    assert_equal "Transaction is linked to a refund", @purchase.not_splittable_reason
  end

  test "a refund in another currency may go over the purchase on the rate alone" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 12, 3), rate: 1.1)

    link = Refund.link!(refund: refund_entry(200, currency: "EUR").transaction, purchase: @purchase)

    assert link.persisted?
    assert @purchase.reload.over_refunded?
    assert_equal Money.new(0, "USD"), @purchase.net_cost
  end

  test "the refunded total converts each refund straight into the asked currency" do
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.new(2026, 12, 3), rate: 0.5)
    Refund.link!(refund: refund_entry(80).transaction, purchase: @purchase)

    assert_equal Money.new(40, "EUR"), @purchase.reload.refunded_amount(currency: "EUR")
  end

  test "a later cap check clears the missing-rate flag" do
    link = Refund.new(inflow_transaction: refund_entry(100, currency: "EUR").transaction, outflow_transaction: @purchase, status: "confirmed")

    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    link.valid?
    assert link.cap_unverified?

    ExchangeRate.unstub(:find_or_fetch_rate)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 12, 3), rate: 1.1)
    link.valid?
    assert_not link.cap_unverified?
  end

  test "linking and confirming lock both transactions before the checks" do
    refund = refund_entry(80).transaction
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("FOR UPDATE") }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      Refund.link!(refund: refund, purchase: @purchase)
    end

    assert queries.any? { |sql| sql.include?(%("transactions")) }, "expected the legs to be locked"
  end

  test "a transfer suggestion can't be confirmed once a leg is refund-linked" do
    refund = refund_entry(80).transaction
    outflow = create_transaction(account: @card, amount: 80, date: Date.new(2026, 12, 3)).transaction
    suggestion = Transfer.create!(inflow_transaction: refund, outflow_transaction: outflow, status: "pending")
    # The link landed while the suggestion was pending, before either saw the other.
    Refund.insert!({ inflow_transaction_id: refund.id, outflow_transaction_id: @purchase.id, status: "confirmed" })

    error = assert_raises(ActiveRecord::RecordInvalid) { suggestion.confirm! }

    assert error.record.errors.of_kind?(:base, :refund_linked)
    assert suggestion.reload.pending?
    assert refund.reload.linked_refund?
  end

  test "marking money as a refund removes a transfer suggestion nobody acted on" do
    kept, dropped = [ "Mine", nil ].map do |notes|
      refund = refund_entry(80).transaction
      outflow = create_transaction(account: @card, amount: 80, date: Date.new(2026, 12, 3)).transaction
      Transfer.create!(inflow_transaction: refund, outflow_transaction: outflow, status: "pending", notes: notes)
    end

    [ kept, dropped ].each { |transfer| transfer.inflow_transaction.update!(kind: "refund") }

    assert_equal [ kept ], Transfer.where(id: [ kept, dropped ]).to_a
    refund = Transaction.find(dropped.inflow_transaction_id)
    assert_nil refund.refund_link_blocker(as: :refund)
    assert Refund.link!(refund: refund, purchase: @purchase).confirmed?
  end

  test "a transfer key-share locks both legs before its refund check" do
    inflow = create_transaction(account: @checking, amount: -80, date: Date.new(2026, 12, 3)).transaction
    outflow = create_transaction(account: @card, amount: 80, date: Date.new(2026, 12, 3)).transaction
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("FOR KEY SHARE") }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      Transfer.create!(inflow_transaction: inflow, outflow_transaction: outflow)
    end

    assert queries.any? { |sql| sql.include?(%("transactions")) }, "expected the legs to be locked"
  end

  test "a refund sees a transfer made after its legs were loaded" do
    refund = refund_entry(80).transaction
    refund.transfer # loaded as nil
    outflow = create_transaction(account: @card, amount: 80, date: Date.new(2026, 12, 3)).transaction
    Transfer.create!(inflow_transaction_id: refund.id, outflow_transaction: outflow, status: "confirmed")

    link = Refund.new(inflow_transaction: refund, outflow_transaction: @purchase, status: "confirmed")

    assert_not link.valid?
    assert link.errors.of_kind?(:inflow_transaction, :transfer)
  end

  test "a split with a refund-linked part can't be edited, unsplit or deleted" do
    split = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3))
    shirt, = split.split!([ { name: "Shirt", amount: 60 }, { name: "Socks", amount: 40 } ])
    Refund.link!(refund: refund_entry(60).transaction, purchase: shirt.transaction)

    assert_raises(Entry::SplitPartRefundLinkedError) { split.resplit!([ { name: "All", amount: 100 } ]) }
    assert_raises(Entry::SplitPartRefundLinkedError) { split.unsplit_once! }
    assert_raises(Entry::SplitPartTransferredError) { split.destroy_unless_split_part_transferred! }
    assert shirt.transaction.reload.refunded?
  end

  test "a pending suggestion on a split part doesn't block the split" do
    split = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3))
    shirt, = split.split!([ { name: "Shirt", amount: 60 }, { name: "Socks", amount: 40 } ])
    Refund.create!(inflow_transaction: refund_entry(60).transaction, outflow_transaction: shirt.transaction, status: "pending")

    assert_difference "Refund.count", -1 do
      assert split.unsplit_once!
    end
  end

  test "a link sees a purchase date edit made after the purchase was loaded" do
    refund = refund_entry(80).transaction
    purchase = Transaction.find(@purchase.id)
    purchase.entry # loaded with its November date
    # Moved after the refund by a user edit that committed in between.
    Entry.where(id: @purchase.entry.id).update_all(date: Date.new(2026, 12, 10))

    link = Refund.new(inflow_transaction: refund, outflow_transaction: purchase, status: "confirmed")

    assert_not link.valid?
    assert link.errors.of_kind?(:base, :dated_before_purchase)
  end

  test "linking checks the purchase as it is now, not as loaded" do
    purchase = Transaction.find(@purchase.id)
    purchase.entry # loaded at 200
    Entry.where(id: @purchase.entry.id).update_all(amount: 100) # saved by another instance

    assert_raises(ActiveRecord::RecordInvalid) do
      Refund.link!(refund: refund_entry(150).transaction, purchase: purchase)
    end
  end

  test "a sign flip removes a link the saving instance never loaded" do
    refund = refund_entry(80)
    refund.transaction.refund_as_inflow # cached as none
    Refund.link!(refund: Transaction.find(refund.entryable_id), purchase: @purchase)

    assert_difference "Refund.count", -1 do
      refund.update!(amount: 80)
    end
    assert_equal "standard", Transaction.find(refund.entryable_id).kind
  end

  test "an amount change that keeps the sign takes no lock" do
    entry = refund_entry(80)
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("FOR UPDATE") }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      entry.update!(amount: -60)
    end

    assert_empty queries
  end

  test "a sign flip locks the transaction before the entry's own update" do
    entry = refund_entry(80)
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FOR UPDATE|\AUPDATE "entries"/) }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      entry.update!(amount: 80)
    end

    lock = queries.index { |sql| sql.include?("FOR UPDATE") && sql.include?(%("transactions")) }
    update = queries.index { |sql| sql.start_with?(%(UPDATE "entries")) }
    assert lock && update && lock < update, "expected the transaction lock before the entry update"
  end

  test "a new transaction reads no refund links" do
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?(%("refunds")) }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      refund_entry(80)
    end

    assert_empty queries
  end

  test "a sign flip on an entry loaded before linking removes the link" do
    entry = refund_entry(80)
    Refund.link!(refund: entry.transaction, purchase: @purchase) # reloads the transaction

    assert_difference "Refund.count", -1 do
      entry.update!(amount: 80)
    end
  end

  test "the cap is checked only for a user who can see every refund, and anyone else is refused at any amount" do
    Refund.link!(refund: refund_entry(150, account: accounts(:connected)).transaction, purchase: @purchase)

    Current.session = users(:family_member).sessions.create!
    [ 1, 80 ].each do |amount| # one that would fit, one that wouldn't
      error = assert_raises(ActiveRecord::RecordInvalid) { Refund.link!(refund: refund_entry(amount).transaction, purchase: @purchase) }
      assert_equal [ I18n.t("activerecord.errors.models.refund.attributes.base.has_hidden_refund") ], error.record.errors.full_messages
    end

    Current.session = users(:family_admin).sessions.create!
    error = assert_raises(ActiveRecord::RecordInvalid) { Refund.link!(refund: refund_entry(80).transaction, purchase: @purchase) }
    assert_includes error.record.errors.full_messages.to_sentence, "$50.00"
  ensure
    Current.reset
  end

  test "incoming money can be a refund with no purchase, money going out can't" do
    refund = refund_entry(80).transaction
    refund.update!(kind: "refund")
    assert refund.reload.refund?
    assert_not refund.linked_refund?

    @purchase.kind = "refund"
    assert_not @purchase.valid?
    assert @purchase.errors.of_kind?(:kind, :refund_not_money_in)
  end

  test "a linked refund keeps its kind until it is unlinked" do
    refund = refund_entry(80).transaction
    link = Refund.link!(refund: refund, purchase: @purchase)

    refund.reload.update!(kind: "standard")
    assert refund.reload.refund?

    link.destroy!
    refund.reload.update!(kind: "standard")
    assert refund.reload.standard?
  end

  test "a refund whose sign flips is no longer a refund" do
    refund = refund_entry(80)
    refund.transaction.update!(kind: "refund")

    refund.update!(amount: 80)

    assert refund.transaction.reload.standard?
  end

  test "an edit that takes a purchase below its refunds saves and is flagged" do
    refund = refund_entry(80)
    Refund.link!(refund: refund.transaction, purchase: @purchase)

    @purchase.entry.update!(amount: 50)
    refund.update!(date: Date.new(2026, 10, 1))

    assert_equal 1, Refund.confirmed.count
    assert @purchase.reload.over_refunded?
  end

  test "a purchase category change locks the purchase and its refunds before its own update" do
    refund = refund_entry(80)
    Refund.link!(refund: refund.transaction, purchase: @purchase)
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FOR UPDATE|\AUPDATE "transactions"/) }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      @purchase.reload.update!(category: @family.categories.create!(name: "Shoes"))
    end

    lock = queries.index { |sql| sql.include?("FOR UPDATE") && sql.include?(%("transactions")) }
    update = queries.index { |sql| sql.start_with?(%(UPDATE "transactions")) }
    assert lock && update && lock < update, "expected the legs locked before the purchase update"
  end

  private
    def refund_entry(amount, date: Date.new(2026, 12, 3), account: @checking, currency: "USD")
      create_transaction(account: account, amount: -amount, date: date, currency: currency, name: "Zalando refund")
    end
end
