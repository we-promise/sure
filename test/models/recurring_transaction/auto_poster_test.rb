require "test_helper"

class RecurringTransaction::AutoPosterTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @account = accounts(:depository)
    @today = Date.new(2026, 8, 25)
  end

  test "posts a transaction for an occurrence that fell due with nothing linked" do
    series = travel_to(@today) { declare_series(category: categories(:food_and_drink)) }

    travel_to @today do
      assert_difference -> { @account.entries.count }, 1 do
        assert_equal 1, poster.post_due!
      end
    end

    entry = @account.entries.find_by!(name: "Rent")
    assert_equal @today, entry.date
    assert_equal "Rent", entry.name
    assert_equal 1200, entry.amount
    assert_equal "USD", entry.currency
    assert_equal categories(:food_and_drink), entry.entryable.category

    occurrence = series.recurring_occurrences.find_by!(due_on: @today)
    assert occurrence.paid?
    allocation = occurrence.allocations.sole
    assert_equal entry, allocation.entry
    assert allocation.from_auto_posted?
  end

  test "posts income as an inflow" do
    travel_to(@today) { declare_series(name: "Salary", amount: -3000, bill_type: "income") }

    travel_to(@today) { poster.post_due! }

    assert_equal(-3000, @account.entries.find_by!(name: "Salary").amount)
  end

  test "posting twice adds one transaction" do
    travel_to(@today) { declare_series }

    travel_to @today do
      poster.post_due!
      assert_no_difference -> { @account.entries.count } do
        assert_equal 0, poster.post_due!
      end
    end
  end

  test "leaves an occurrence that is not due yet" do
    travel_to(@today - 3.days) do
      declare_series(first_due: @today)

      assert_no_difference -> { @account.entries.count } do
        poster.post_due!
      end
    end
  end

  test "leaves an occurrence a transaction is already linked to" do
    series = travel_to(@today) { declare_series }
    occurrence = series.recurring_occurrences.find_by!(due_on: @today)
    entry = create_transaction(account: @account, date: @today, amount: 1150, name: "Rent")
    RecurringTransaction::Allocator.new(occurrence).allocate!(entry: entry)

    travel_to @today do
      assert_no_difference -> { @account.entries.count } do
        poster.post_due!
      end
    end
  end

  test "leaves an occurrence with a suggested match waiting for review" do
    series = travel_to(@today) { declare_series }
    occurrence = series.recurring_occurrences.find_by!(due_on: @today)
    entry = create_transaction(account: @account, date: @today, amount: 1100, name: "Rent")
    RecurringTransaction::Allocator.new(occurrence).allocate_matched!(
      entry: entry, state: "suggested", confidence: 0.7, signals: {}
    )

    travel_to @today do
      assert_no_difference -> { @account.entries.count } do
        poster.post_due!
      end
    end
  end

  test "does not post what was already due when auto-posting was switched on" do
    series = travel_to(@today) { declare_series(auto_post: false) }

    travel_to @today + 2.days do
      series.update!(auto_post: true)

      assert_no_difference -> { @account.entries.count } do
        poster.post_due!
      end
    end

    travel_to @today + 1.month do
      assert_difference -> { @account.entries.count }, 1 do
        poster.post_due!
      end
    end
  end

  test "does not post again after the posted transaction is deleted" do
    travel_to(@today) { declare_series }

    travel_to @today do
      poster.post_due!
      @account.entries.find_by!(name: "Rent").destroy!

      assert_no_difference -> { @account.entries.count } do
        poster.post_due!
      end
    end
  end

  test "skips series that are off, paused or on a linked account" do
    travel_to @today do
      declare_series(name: "Off", auto_post: false)
      declare_series(name: "Paused").update!(status: "paused")
      linked = declare_series(name: "Linked")
      linked.update_columns(account_id: accounts(:connected).id)

      assert_no_difference -> { Entry.count } do
        assert_equal 0, poster.post_due!
      end
    end
  end

  test "skips series whose account is disabled or being deleted" do
    travel_to @today do
      declare_series

      %w[disabled pending_deletion].each do |status|
        @account.update_columns(status: status)

        assert_not poster.due?, "due on a #{status} account"
        assert_no_difference -> { Entry.count } do
          assert_equal 0, poster.post_due!
        end
      end
    end
  end

  test "skips a series whose account is disabled after the due query" do
    travel_to @today do
      series = declare_series
      due = series.recurring_occurrences.find_by!(due_on: @today)
      @account.disable!

      poster_with_stale_query = poster
      poster_with_stale_query.stubs(:due_occurrences).returns(RecurringOccurrence.where(id: due.id))

      assert_no_difference -> { Entry.count } do
        assert_equal 0, poster_with_stale_query.post_due!
      end
    end
  end

  test "posts on the snoozed date" do
    series = travel_to(@today - 1.day) { declare_series(first_due: @today) }
    series.recurring_occurrences.find_by!(due_on: @today).snooze!(@today + 2.days)

    travel_to(@today) { assert_equal 0, poster.post_due! }

    travel_to(@today + 2.days) { assert_equal 1, poster.post_due! }
    assert_equal @today + 2.days, @account.entries.find_by!(name: "Rent").date
  end

  test "one failing occurrence does not stop the others" do
    travel_to @today do
      declare_series(name: "Rent")
      declare_series(name: "Gym", amount: 40)
      RecurringTransaction::Allocator.any_instance.stubs(:allocate!).raises(StandardError).then.returns(nil)

      # The first occurrence's transaction rolls back with its failed link.
      assert_difference -> { @account.entries.count }, 1 do
        assert_equal 1, poster.post_due!
      end
    end
  end

  test "judges due on the family's calendar, not the server's" do
    @family.update!(timezone: "America/Los_Angeles")
    travel_to(Time.utc(2026, 8, 25, 12)) { declare_series }

    # 05:30 UTC on the 25th is still the evening of the 24th in Los Angeles.
    travel_to(Time.utc(2026, 8, 25, 5, 30)) { assert_equal 0, poster.post_due! }
    travel_to(Time.utc(2026, 8, 25, 15)) { assert_equal 1, poster.post_due! }
  end

  test "rechecks the switch under the lock, after the due occurrences were read" do
    series = travel_to(@today) { declare_series }
    picked = series.recurring_occurrences.where(due_on: @today).includes(recurring_transaction: :account).to_a
    RecurringTransaction.find(series.id).update!(auto_post: false)

    travel_to @today do
      stale_read = poster
      stale_read.stubs(:due_occurrences).returns(picked)
      assert_equal 0, stale_read.post_due!
    end
  end

  test "rechecks a snooze under the lock, after the due occurrences were read" do
    series = travel_to(@today) { declare_series }
    picked = series.recurring_occurrences.where(due_on: @today).to_a
    RecurringOccurrence.find(picked.first.id).snooze!(@today + 3.days)

    travel_to @today do
      stale_read = poster
      stale_read.stubs(:due_occurrences).returns(picked)
      assert_equal 0, stale_read.post_due!
    end
  end

  test "counts a posting whose follow-up scheduling failed, and still tries the other" do
    travel_to(@today) { declare_series }
    Entry.any_instance.stubs(:sync_account_later).raises(StandardError, "queue down")
    Entry.any_instance.expects(:apply_immediate_rules_later).once

    travel_to(@today) { assert_equal 1, poster.post_due! }
  end

  test "a restore keeps the day auto-posting was switched on" do
    travel_to @today do
      series = declare_series(name: "Restored", auto_post: false)
      series.assign_attributes(auto_post: true, auto_post_from: @today - 2.months)
      series.restoring_from_export = true
      series.save!

      assert_equal @today - 2.months, series.reload.auto_post_from
    end
  end

  test "an enabled series replayed without a start date starts today" do
    travel_to @today do
      series = declare_series(name: "Replayed", auto_post: false)
      series.assign_attributes(auto_post: true, auto_post_from: nil)
      series.restoring_from_export = true
      series.save!
      assert_equal @today, series.reload.auto_post_from

      series.update_column(:auto_post_from, nil)
      series.reload.update!(notes: "saved again")
      assert_equal @today, series.reload.auto_post_from
    end
  end

  test "leaves an occurrence when a matching transaction was entered after matching began" do
    travel_to(@today) { declare_series }
    matched_at = travel_to(@today) { Time.current }
    travel_to(@today + 1.minute) { create_transaction(account: @account, date: @today, amount: 1200, name: "Rent paid") }

    travel_to @today do
      assert_no_difference -> { @account.entries.count } do
        assert_equal 0, poster.post_due!(matched_at: matched_at)
      end
    end
  end

  test "posts when nothing like the payment was entered after matching began" do
    travel_to(@today) { declare_series }
    travel_to(@today - 1.day) { create_transaction(account: @account, date: @today - 1.day, amount: 1150, name: "Groceries") }

    travel_to(@today) { assert_equal 1, poster.post_due!(matched_at: Time.current) }
  end

  test "resuming a paused series does not post what fell due during the pause" do
    series = travel_to(@today - 1.day) { declare_series }
    travel_to(@today - 1.day) { series.mark_inactive! }

    travel_to Date.new(2026, 10, 10) do
      enabled_at = series.reload.auto_post_enabled_at
      series.mark_active!

      assert series.recurring_occurrences.open_status.exists?(due_on: Date.new(2026, 9, 25))
      assert_equal 0, poster.post_due!
      assert_equal enabled_at, series.reload.auto_post_enabled_at
    end

    travel_to(Date.new(2026, 10, 25)) { assert_equal 1, poster.post_due! }
  end

  test "what fell due while the account or the family's switch was off is not posted afterwards" do
    link = nil
    switches = {
      "disabled account" => [ -> { @account.disable! }, -> { @account.enable! } ],
      "linked account" => [
        -> { link = AccountProvider.create!(account: @account, provider: plaid_accounts(:one)) },
        -> { link.destroy! }
      ],
      "recurring switched off" => [
        -> { @family.update!(recurring_transactions_disabled: true) },
        -> { @family.update!(recurring_transactions_disabled: false) }
      ]
    }

    switches.each do |name, (off, on)|
      series = travel_to(@today - 1.day) { declare_series(name: name) }
      travel_to(@today - 1.day) { off.call }

      travel_to @today + 5.days do
        on.call
        @account.reload
        assert_equal @today + 5.days, series.reload.auto_post_from, name
        assert_equal 0, poster.post_due!, name
      end

      travel_to(Date.new(2026, 9, 25)) { assert_equal 1, poster.post_due!, name }
      series.destroy!
      @account.entries.where(name: name).destroy_all
    end
  end

  test "does not post again after the posted transaction is unlinked" do
    series = travel_to(@today) { declare_series }

    travel_to @today do
      poster.post_due!
      occurrence = series.recurring_occurrences.find_by!(due_on: @today)
      RecurringTransaction::Allocator.new(occurrence).unallocate!(occurrence.allocations.sole, reject: true)
      assert occurrence.reload.scheduled?

      assert_no_difference -> { @account.entries.count } do
        assert_equal 0, poster.post_due!
      end
    end
  end

  test "leaves a bill whose payment was entered before the matching window until it is rejected" do
    series = travel_to(@today - 10.days) { declare_series(first_due: @today) }
    early = create_transaction(account: @account, date: @today - 4.days, amount: 1200, name: "Paid the landlord")

    travel_to @today do
      RecurringTransaction::Matcher.new(@family).run!
      assert_equal 0, poster.post_due!

      RecurringMatchRejection.create!(recurring_transaction: series, entry: early)
      assert_equal 1, poster.post_due!
    end
  end

  test "a payment nearer the previous due date does not hold a bill up" do
    travel_to(@today - 20.days) { declare_series(first_due: @today) }
    create_transaction(account: @account, date: @today - 20.days, amount: 1200, name: "Rent")

    travel_to(@today) { assert_equal 1, poster.post_due! }
  end

  test "posts when the only suggestion's transaction was deleted" do
    series = travel_to(@today) { declare_series }
    suggested = create_transaction(account: @account, date: @today, amount: 1200, name: "Landlord")

    travel_to @today do
      occurrence = series.recurring_occurrences.find_by!(due_on: @today)
      occurrence.allocations.create!(entry: suggested, allocated_amount: 1200, currency: "USD", state: "suggested", source: "auto_matched")
      suggested.destroy!

      assert_equal 1, poster.post_due!
      assert occurrence.allocations.reload.sole.from_auto_posted?
    end
  end

  test "a renamed bill's own postings are not detected as another bill" do
    first_due = Date.new(2026, 5, 25)
    series = travel_to(first_due) { declare_series(first_due: first_due) }
    travel_to(first_due) { series.update!(name: "Flat") }

    4.times { |month| travel_to(first_due + month.months) { RecurringTransaction::Pipeline.new(@family).run! } }

    assert_equal 4, @account.entries.where(name: "Flat", amount: 1200).count
    assert_equal [ series ], @family.recurring_transactions.where(name: [ "Rent", "Flat" ]).to_a
  end

  test "leaves a series restored by a session that has not completed, a failed one included" do
    restored = travel_to(@today) { declare_series(name: "Restored") }
    travel_to(@today) { declare_series(name: "Unrelated") }
    session = @family.import_sessions.create!(import_type: "SureImport", status: "importing")
    ImportSourceMapping.create!(import_session: session, family: @family, source_type: "RecurringTransaction",
                                source_id: "source-series", target: restored)

    travel_to @today do
      assert_equal 1, poster.post_due!
      assert_not @account.entries.exists?(name: "Restored")

      session.update!(status: "failed")
      assert_equal 0, poster.post_due!

      session.update!(status: "complete")
      assert_equal 1, poster.post_due!
    end
  end

  test "switching posting off and on again releases a series a failed restore holds" do
    series = travel_to(@today - 2.days) { declare_series(name: "Restored", first_due: @today) }
    session = travel_to(@today - 1.day) do
      @family.import_sessions.create!(import_type: "SureImport", status: "failed").tap do |failed|
        series.restoring_from_export = true
        series.update!(notes: "replayed")
        ImportSourceMapping.create!(import_session: failed, family: @family, source_type: "RecurringTransaction",
                                    source_id: "source-series", target: series)
      end
    end

    travel_to @today do
      assert_equal 0, poster.post_due!

      edited = RecurringTransaction.find(series.id)
      edited.update!(auto_post: false)
      edited.update!(auto_post: true)
      assert_equal 1, poster.post_due!
    end
    assert session.reload.failed?
  end

  test "switching posting off and on again does not release a series while its restore is running" do
    series = travel_to(@today - 2.days) { declare_series(name: "Restored", first_due: @today) }
    session = @family.import_sessions.create!(import_type: "SureImport", status: "importing")
    travel_to(@today - 1.day) do
      ImportSourceMapping.create!(import_session: session, family: @family, source_type: "RecurringTransaction",
                                  source_id: "source-series", target: series)
    end
    occurrence = series.recurring_occurrences.find_by!(due_on: @today)

    travel_to @today do
      series.update!(auto_post: false)
      series.update!(auto_post: true)

      assert_no_difference -> { @account.entries.count } do
        assert_equal 0, poster.post_due!
        stale_read = poster
        stale_read.stubs(:due_occurrences).returns([ occurrence ])
        assert_equal 0, stale_read.post_due!, "nor under the lock"
      end

      # The next chunk brings the payment the export had.
      RecurringTransaction::Allocator.new(occurrence).allocate!(amount: 1200, paid_on: @today)
      session.update!(status: "complete")
      assert_no_difference(-> { @account.entries.count }) { poster.post_due! }
    end
  end

  test "a restore switching posting on does not release the series it holds" do
    series = travel_to(@today - 2.days) { declare_series(name: "Restored", auto_post: false, first_due: @today) }
    travel_to(@today - 1.day) do
      session = @family.import_sessions.create!(import_type: "SureImport", status: "importing")
      series.assign_attributes(auto_post: true, auto_post_from: @today - 1.month)
      series.restoring_from_export = true
      series.save!
      ImportSourceMapping.create!(import_session: session, family: @family, source_type: "RecurringTransaction",
                                  source_id: "source-series", target: series)
    end

    assert_nil series.reload.auto_post_enabled_at
    travel_to(@today) { assert_equal 0, poster.post_due! }
  end

  test "rechecks an unfinished restore under the lock, after the due occurrences were read" do
    series = travel_to(@today) { declare_series }
    picked = series.recurring_occurrences.where(due_on: @today).to_a
    session = @family.import_sessions.create!(import_type: "SureImport", status: "importing")
    ImportSourceMapping.create!(import_session: session, family: @family, source_type: "RecurringTransaction",
                                source_id: "source-series", target: series)

    travel_to @today do
      stale_read = poster
      stale_read.stubs(:due_occurrences).returns(picked)
      assert_equal 0, stale_read.post_due!
    end
  end

  test "leaves an occurrence when a transaction was edited into the payment after matching began" do
    travel_to(@today) { declare_series }
    edited = travel_to(@today - 1.day) { create_transaction(account: @account, date: @today, amount: 15, name: "Typo") }
    matched_at = travel_to(@today) { Time.current }
    travel_to(@today + 1.minute) { edited.update!(amount: 1200) }

    travel_to(@today) { assert_equal 0, poster.post_due!(matched_at: matched_at) }
  end

  test "rechecks the account under the lock, after the due occurrences were read" do
    series = travel_to(@today) { declare_series }
    picked = series.recurring_occurrences.where(due_on: @today).includes(recurring_transaction: :account).to_a
    Account.where(id: @account.id).update_all(plaid_account_id: plaid_accounts(:one).id)

    travel_to @today do
      stale_read = poster
      stale_read.stubs(:due_occurrences).returns(picked)
      assert_equal 0, stale_read.post_due!
    end
  end

  test "enabling requires a manual account that is not a transfer" do
    travel_to @today do
      series = declare_series(auto_post: false)

      series.assign_attributes(auto_post: true, account: nil)
      assert_not series.valid?
      assert series.errors.of_kind?(:auto_post, :account_required)

      series.account = accounts(:connected)
      assert_not series.valid?
      assert series.errors.of_kind?(:auto_post, :manual_account_required)

      series.account = @account
      series.destination_account = accounts(:credit_card)
      assert_not series.valid?
      assert series.errors.of_kind?(:auto_post, :transfer_unsupported)
    end
  end

  test "is not due for a series whose account was linked to a provider later" do
    travel_to(@today) { declare_series }
    Account.where(id: @account.id).update_all(plaid_account_id: plaid_accounts(:one).id)

    travel_to @today do
      assert_not poster.due?
      assert_not @family.recurring_transactions.auto_posting.exists?
    end
  end

  test "leaves a payday when a deposit too far off to link could be the pay" do
    series = travel_to(@today) { declare_series(name: "Salary", amount: -2000, bill_type: "income") }
    deposit = create_transaction(account: @account, date: @today, amount: -2100, name: "Salary")

    travel_to @today do
      RecurringTransaction::Matcher.new(@family).run!
      occurrence = series.recurring_occurrences.find_by!(due_on: @today)
      assert_empty occurrence.allocations

      assert_no_difference -> { @account.entries.count } do
        assert_equal 0, poster.post_due!
      end
      assert occurrence.reload.scheduled?
      assert_empty occurrence.allocations

      # Told it is something else, the deposit no longer holds the payday up.
      RecurringMatchRejection.create!(recurring_transaction: series, entry: deposit)
      assert_equal 1, poster.post_due!
    end
  end

  test "an unrelated deposit does not hold a payday up" do
    travel_to(@today) { declare_series(name: "Salary", amount: -2000, bill_type: "income") }
    create_transaction(account: @account, date: @today, amount: -2100, name: "Tax refund")
    create_transaction(account: @account, date: @today, amount: -500, name: "Salary")

    travel_to(@today) { assert_equal 1, poster.post_due! }
  end

  test "editing a posted transaction corrects the payment and keeps the expected amount" do
    series = travel_to(@today) { declare_series(amount: 100) }
    travel_to(@today) { poster.post_due! }
    occurrence = series.recurring_occurrences.find_by!(due_on: @today)

    @account.entries.find_by!(name: "Rent").update!(amount: 80, date: @today - 2.days)

    allocation = occurrence.allocations.sole
    assert_equal 80, allocation.allocated_amount
    assert_equal 80, allocation.source_amount
    assert_equal @today - 2.days, allocation.paid_on
    assert_equal 100, occurrence.reload.expected_amount
    assert occurrence.paid?

    series.update!(amount_strategy: "last")
    following = series.recurring_occurrences.where("due_on > ?", @today).order(:due_on).first
    assert_equal 80, following.resolved_expected_amount
  end

  test "editing posted income corrects the payment as a magnitude" do
    series = travel_to(@today) { declare_series(name: "Salary", amount: -3000, bill_type: "income") }
    travel_to(@today) { poster.post_due! }

    @account.entries.find_by!(name: "Salary").update!(amount: -3300)

    assert_equal 3300, series.recurring_occurrences.find_by!(due_on: @today).allocations.sole.allocated_amount
  end

  test "editing a posted transaction leaves a payment that is not the only one" do
    series = travel_to(@today) { declare_series(amount: 100) }
    travel_to(@today) { poster.post_due! }
    occurrence = series.recurring_occurrences.find_by!(due_on: @today)
    posted = occurrence.allocations.sole
    RecurringTransaction::Allocator.new(occurrence).allocate!(amount: 20, paid_on: @today)

    @account.entries.find_by!(name: "Rent").update!(amount: 80)

    assert_equal 100, posted.reload.allocated_amount
  end

  test "editing a posted transaction into a refund or zero leaves the payment" do
    series = travel_to(@today) { declare_series(amount: 100) }
    travel_to(@today) { poster.post_due! }
    entry = @account.entries.find_by!(name: "Rent")

    [ 0, -100 ].each { |amount| entry.update!(amount: amount) }

    assert_equal 100, series.recurring_occurrences.find_by!(due_on: @today).allocations.sole.allocated_amount
  end

  private
    def poster
      RecurringTransaction::AutoPoster.new(@family)
    end

    def declare_series(name: "Rent", amount: 1200, bill_type: "bill", auto_post: true, first_due: @today, category: nil)
      series = @family.recurring_transactions.new(
        name: name, amount: amount, currency: "USD", account: @account, bill_type: bill_type,
        category: category, status: "active", manual: true, occurrence_count: 0, auto_post: auto_post,
        expected_day_of_month: first_due.day, anchor_date: first_due,
        last_occurrence_date: first_due, next_expected_date: first_due
      )
      RecurringTransaction::FrequencyPreset.apply(series, preset: "monthly", day_of_month: first_due.day)
      series.save!
      series
    end
end
