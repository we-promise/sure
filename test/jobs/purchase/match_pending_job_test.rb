require "test_helper"

class Purchase::MatchPendingJobTest < ActiveJob::TestCase
  include EntriesTestHelper

  setup do
    @ordered_on = Date.current - 5.days
    @purchase = purchases(:allegro_awaiting)
    @purchase.update!(ordered_on: @ordered_on, total: BigDecimal("249.99"), currency: "USD")
  end

  test "a payment that arrives later is linked" do
    entry = payment(date: @ordered_on + 1.day)

    perform

    assert_equal entry.entryable, @purchase.reload.linked_transaction
    assert_equal "matched", @purchase.status
  end

  test "an unmatched purchase still matches a statement imported weeks later" do
    @purchase.update!(status: :unmatched)

    travel_to @ordered_on + 40.days do
      payment(date: @ordered_on + 2.days)
      perform
    end

    assert_equal "matched", @purchase.reload.status
  end

  test "a purchase that gets several candidates asks for a pick" do
    first = payment(date: @ordered_on)
    second = payment(date: @ordered_on + 1.day)

    perform

    assert_equal "needs_matching", @purchase.reload.status
    assert_equal [ first.id, second.id ], @purchase.match_candidate_entry_ids
  end

  test "a payment changed after the matcher chose it is left for a later run, without a log" do
    entry = payment(date: @ordered_on + 1.day)
    chosen = Entry.find(entry.id)
    Purchase::Matcher.any_instance.stubs(:result).returns(Purchase::Matcher::Result.new(kind: :single, entries: [ chosen ]))
    Entry.where(id: entry.id).update_all(amount: BigDecimal("300.00"))

    perform

    assert_equal "awaiting_payment", @purchase.reload.status
    assert_nil @purchase.transaction_id
    assert_not DebugLogEntry.exists?(source: "Purchase::MatchPendingJob")
  end

  test "the payment's rows are locked before the purchase, in ReceiptLocks' order" do
    payment(date: @ordered_on + 1.day)
    statements = []
    callback = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("FOR UPDATE") }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { perform }

    assert_equal %w[users accounts transactions entries purchases], statements.first(5).map { _1[/FROM "(\w+)"/, 1] }
    assert_equal "matched", @purchase.reload.status
  end

  test "purchases older than the horizon are left alone" do
    @purchase.update!(ordered_on: Date.current - Purchase::MATCH_HORIZON_DAYS - 1.day)
    payment(date: @purchase.ordered_on)

    perform

    assert_equal "awaiting_payment", @purchase.reload.status
  end

  test "a candidate list is refreshed and a sole remaining candidate is linked" do
    first = payment(date: @ordered_on)
    second = payment(date: @ordered_on + 1.day)
    @purchase.apply_match!
    assert_equal "needs_matching", @purchase.reload.status

    second.destroy!
    perform

    assert_equal first.entryable, @purchase.reload.linked_transaction
  end

  test "a scanned receipt's purchase is left alone" do
    scan = attach_receipt(payment(date: @ordered_on))
    other = payment(date: @ordered_on, amount: BigDecimal("12.00"))
    scan.purchase.update!(total: BigDecimal("12.00"), currency: "USD", ordered_on: @ordered_on)

    perform

    assert_not_equal other.entryable, scan.purchase.reload.linked_transaction
  end

  test "one failing purchase doesn't stop the others" do
    other = Purchase.create!(family: @purchase.family, user: @purchase.user, source: :email, status: :awaiting_payment,
                             ordered_on: @ordered_on, total: BigDecimal("12.00"), currency: "USD")
    payment(date: @ordered_on, amount: BigDecimal("12.00"))
    # Fails for the first purchase it checks; the second must still be checked.
    Purchase::Matcher.any_instance.expects(:result).twice
      .raises(StandardError, "boom").then.returns(Purchase::Matcher::Result.new(kind: :none, entries: []))

    assert_nothing_raised { perform }
    assert DebugLogEntry.exists?(source: "Purchase::MatchPendingJob")
    assert other.reload.status.in?(%w[awaiting_payment matched])
  end

  private
    def perform
      Purchase::MatchPendingJob.perform_now
    end

    def payment(date:, amount: BigDecimal("249.99"))
      create_transaction(account: accounts(:depository), date:, amount:, currency: "USD", name: "AMAZON MKTP")
    end
end
