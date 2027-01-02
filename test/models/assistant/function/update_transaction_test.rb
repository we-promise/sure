require "test_helper"

class Assistant::Function::UpdateTransactionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @user = users(:family_admin)
    @transaction = transactions(:one)
    @function = Assistant::Function::UpdateTransaction.new(@user)
  end

  test "updates category notes and tags" do
    category = categories(:subcategory)
    tag = tags(:one)

    result = @function.call(
      "id" => @transaction.id,
      "category_id" => category.id,
      "notes" => "Updated by assistant",
      "tag_ids" => [ tag.id ]
    )

    assert_equal true, result[:success]

    @transaction.reload
    assert_equal category, @transaction.category
    assert_equal "Updated by assistant", @transaction.entry.notes
    assert_equal [ tag.id ], @transaction.tag_ids
  end

  test "clears category merchant notes and tags when explicitly requested" do
    @transaction.update!(category: categories(:food_and_drink), merchant: merchants(:amazon))
    @transaction.tags = [ tags(:one) ]

    result = @function.call(
      "id" => @transaction.id,
      "category_id" => nil,
      "merchant_id" => nil,
      "notes" => nil,
      "tag_ids" => []
    )

    assert_equal true, result[:success]

    @transaction.reload
    assert_nil @transaction.category
    assert_nil @transaction.merchant
    assert_nil @transaction.entry.notes
    assert_empty @transaction.tags
    assert @transaction.locked?(:tag_ids)
  end

  test "rejects categories outside the family" do
    other_category = Category.create!(
      family: families(:empty),
      name: "Other",
      color: "#e99537",
      lucide_icon: "tag"
    )

    result = @function.call(
      "id" => @transaction.id,
      "category_id" => other_category.id
    )

    assert_equal false, result[:success]
    assert_equal "invalid_category", result[:error]
  end

  test "does not let read-only collaborators update transactions" do
    transaction = transactions(:transfer_in)
    function = Assistant::Function::UpdateTransaction.new(users(:family_member))

    result = function.call("id" => transaction.id, "notes" => "Should not be saved")

    assert_equal false, result[:success]
    assert_equal "not_authorized", result[:error]
    assert_nil transaction.reload.entry.notes
  end

  test "lets read-write collaborators update annotations but not names" do
    transaction = transactions(:transfer_in)
    transaction.entry.account.account_shares.find_by!(user: users(:family_member)).update!(permission: "read_write")
    function = Assistant::Function::UpdateTransaction.new(users(:family_member))

    annotation_result = function.call("id" => transaction.id, "notes" => "Shared note")
    rename_result = function.call("id" => transaction.id, "name" => "Renamed transaction")

    assert_equal true, annotation_result[:success]
    assert_equal "Shared note", transaction.reload.entry.notes
    assert_equal false, rename_result[:success]
    assert_equal "not_authorized", rename_result[:error]
    assert_equal "Payment received from checking account", transaction.reload.entry.name
  end

  test "runs rules set to apply immediately on the changed transaction" do
    @user.family.rules.create!(name: "Immediate", resource_type: "transaction", active: true, apply_immediately: true,
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])

    result = @function.call("id" => @transaction.id, "notes" => "Updated by assistant")

    assert_equal true, result[:success]
    assert_enqueued_with(job: ApplyImmediateRulesJob, args: [ @user.family, { transaction_ids: [ @transaction.id ] } ])
  end

  test "an update that changes nothing runs no immediate rules" do
    @user.family.rules.create!(name: "Immediate", resource_type: "transaction", active: true, apply_immediately: true,
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])

    result = @function.call("id" => @transaction.id, "name" => @transaction.entry.name)

    assert_equal true, result[:success]
    assert_no_enqueued_jobs(only: ApplyImmediateRulesJob)
  end

  test "marks a transaction one-time and back to regular" do
    assert @transaction.standard?

    result = @function.call("id" => @transaction.id, "one_time" => true)

    assert_equal true, result[:success]
    assert_equal "one_time", result[:transaction][:kind]
    assert @transaction.reload.one_time?

    result = @function.call("id" => @transaction.id, "one_time" => false)

    assert_equal true, result[:success]
    assert_equal "standard", result[:transaction][:kind]
    assert @transaction.reload.standard?
  end

  test "marking one-time keeps category, notes and tags" do
    tag = tags(:one)

    result = @function.call(
      "id" => @transaction.id,
      "one_time" => true,
      "notes" => "Hospital bill",
      "tag_ids" => [ tag.id ]
    )

    assert_equal true, result[:success]

    @transaction.reload
    assert @transaction.one_time?
    assert_equal categories(:food_and_drink), @transaction.category
    assert_equal "Hospital bill", @transaction.entry.notes
    assert_equal [ tag.id ], @transaction.tag_ids
  end

  test "locks the kind when tags are set in the same call" do
    result = @function.call("id" => @transaction.id, "one_time" => true, "tag_ids" => [ tags(:one).id ])

    assert_equal true, result[:success]
    @transaction.reload
    assert @transaction.locked?(:kind)
    assert @transaction.locked?(:tag_ids)
  end

  test "marks the entry user-modified when the kind changes, so syncs keep it" do
    assert_not @transaction.entry.user_modified?

    @function.call("id" => @transaction.id, "notes" => "Just a note")
    assert_not @transaction.entry.reload.user_modified?

    @function.call("id" => @transaction.id, "one_time" => true)
    assert @transaction.entry.reload.user_modified?
  end

  test "does not mark split transactions one-time" do
    @transaction.entry.split!([
      { name: "Part one", amount: @transaction.entry.amount / 2, category_id: nil },
      { name: "Part two", amount: @transaction.entry.amount - (@transaction.entry.amount / 2), category_id: nil }
    ])

    result = @function.call("id" => @transaction.id, "one_time" => true)

    assert_equal false, result[:success]
    assert_equal "split_parent", result[:error]
    assert @transaction.reload.standard?
  end

  test "re-checks the kind under the row lock before marking one-time" do
    stale = Transaction.find(@transaction.id)
    Transaction.where(id: @transaction.id).update_all(kind: "funds_movement")
    @function.stubs(:find_transaction).returns(stale)

    result = @function.call("id" => @transaction.id, "one_time" => true)

    assert_equal false, result[:success]
    assert_equal "not_one_time_eligible", result[:error]
    assert @transaction.reload.funds_movement?
  end

  test "does not mark transfer legs one-time" do
    @transaction.update!(kind: "funds_movement")

    result = @function.call("id" => @transaction.id, "one_time" => true)

    assert_equal false, result[:success]
    assert_equal "not_one_time_eligible", result[:error]
    assert @transaction.reload.funds_movement?
  end

  test "rejects a non-boolean one_time" do
    result = @function.call("id" => @transaction.id, "one_time" => "yes")

    assert_equal false, result[:success]
    assert_equal "invalid_one_time", result[:error]
    assert @transaction.reload.standard?
  end

  test "does not let read-write collaborators change one-time" do
    transaction = transactions(:transfer_in)
    transaction.update!(kind: "standard")
    transaction.entry.account.account_shares.find_by!(user: users(:family_member)).update!(permission: "read_write")
    function = Assistant::Function::UpdateTransaction.new(users(:family_member))

    result = function.call("id" => transaction.id, "one_time" => true)

    assert_equal false, result[:success]
    assert_equal "not_authorized", result[:error]
    assert transaction.reload.standard?
  end

  test "sets the investment activity label and locks it" do
    transaction = investment_transaction

    result = @function.call("id" => transaction.id, "investment_activity_label" => "Dividend")

    assert_equal true, result[:success]
    assert_equal "Dividend", result[:transaction][:investment_activity_label]
    transaction.reload
    assert_equal "Dividend", transaction.investment_activity_label
    assert transaction.locked?(:investment_activity_label)
  end

  test "clears the investment activity label with null" do
    transaction = investment_transaction(investment_activity_label: "Interest")

    result = @function.call("id" => transaction.id, "investment_activity_label" => nil)

    assert_equal true, result[:success]
    assert_nil result[:transaction][:investment_activity_label]
    transaction.reload
    assert_nil transaction.investment_activity_label
    assert transaction.locked?(:investment_activity_label)
  end

  test "rejects an investment activity label outside the list and saves nothing" do
    transaction = investment_transaction(investment_activity_label: "Interest")

    [ "dividend", "", false, 1 ].each do |value|
      result = @function.call("id" => transaction.id, "investment_activity_label" => value, "notes" => "Should not be saved")

      assert_equal false, result[:success], value.inspect
      assert_equal "invalid_activity_label", result[:error]
      assert_includes result[:message], "Dividend"
    end

    transaction.reload
    assert_equal "Interest", transaction.investment_activity_label
    assert_nil transaction.entry.notes
  end

  test "leaves the investment activity label unchanged when it is omitted" do
    transaction = investment_transaction(investment_activity_label: "Contribution")

    result = @function.call("id" => transaction.id, "notes" => "Monthly deposit")

    assert_equal true, result[:success]
    assert_equal "Contribution", result[:transaction][:investment_activity_label]
    transaction.reload
    assert_equal "Contribution", transaction.investment_activity_label
    assert_not transaction.locked?(:investment_activity_label)
  end

  test "a cleared investment activity label stays cleared after the next provider import" do
    import = { external_id: "broker_dividend_1", amount: -12.50, currency: "USD", date: Date.current,
               name: "Dividend payout", source: "plaid", investment_activity_label: "Dividend" }
    adapter = Account::ProviderImportAdapter.new(accounts(:investment))
    transaction = adapter.import_transaction(**import).transaction
    assert_equal "Dividend", transaction.investment_activity_label

    result = @function.call("id" => transaction.id, "investment_activity_label" => nil)

    assert_equal true, result[:success]
    assert transaction.entry.reload.user_modified?

    adapter.import_transaction(**import)

    assert_nil transaction.reload.investment_activity_label
  end

  test "relabelling a synced contribution makes it an ordinary transaction, also after the next provider import" do
    import = { external_id: "broker_contribution_1", amount: -500, currency: "USD", date: Date.current,
               name: "Tax refund", source: "plaid", investment_activity_label: "Contribution" }
    adapter = Account::ProviderImportAdapter.new(accounts(:investment))
    transaction = adapter.import_transaction(**import).transaction
    assert_equal "investment_contribution", transaction.kind

    result = @function.call("id" => transaction.id, "investment_activity_label" => "Other")

    assert_equal true, result[:success]
    assert_equal "standard", result[:transaction][:kind]
    assert_nil result[:transaction][:category]

    adapter.import_transaction(**import)

    assert_equal "standard", transaction.reload.kind
    assert_nil transaction.category
  end

  test "relabelling back to Contribution keeps an ordinary kind or an empty category sent in the same call" do
    adapter = Account::ProviderImportAdapter.new(accounts(:investment))
    { "one_time" => false, "category_id" => nil }.each do |param, value|
      transaction = adapter.import_transaction(
        external_id: "broker_contribution_#{param}", amount: -500, currency: "USD", date: Date.current,
        name: "Tax refund", source: "plaid", investment_activity_label: "Contribution"
      ).transaction
      @function.call("id" => transaction.id, "investment_activity_label" => "Other")

      result = @function.call("id" => transaction.id, "investment_activity_label" => "Contribution", param => value)

      assert_equal true, result[:success]
      assert_equal param == "one_time" ? "standard" : "investment_contribution", result[:transaction][:kind]
      assert_nil result[:transaction][:category]
    end
  end

  test "locks the investment activity label when tags are set in the same call" do
    transaction = investment_transaction

    result = @function.call("id" => transaction.id, "investment_activity_label" => "Fee", "tag_ids" => [ tags(:one).id ])

    assert_equal true, result[:success]
    transaction.reload
    assert transaction.locked?(:investment_activity_label)
    assert transaction.locked?(:tag_ids)
  end

  test "does not let read-write collaborators change the investment activity label" do
    transaction = transactions(:transfer_in)
    transaction.entry.account.account_shares.find_by!(user: users(:family_member)).update!(permission: "read_write")
    function = Assistant::Function::UpdateTransaction.new(users(:family_member))

    result = function.call("id" => transaction.id, "investment_activity_label" => "Dividend")

    assert_equal false, result[:success]
    assert_equal "not_authorized", result[:error]
    assert_nil transaction.reload.investment_activity_label
  end

  test "changes the date and locks it" do
    new_date = 5.days.ago.to_date

    result = @function.call("id" => @transaction.id, "date" => new_date.iso8601)

    assert_equal true, result[:success]
    assert_equal new_date, result[:transaction][:date]
    entry = @transaction.entry.reload
    assert_equal new_date, entry.date
    assert_equal 10, entry.amount
    assert entry.locked?(:date)
    assert_not entry.locked?(:amount)
  end

  test "changes the amount and locks it" do
    result = @function.call("id" => @transaction.id, "amount" => 12.5)

    assert_equal true, result[:success]
    assert_equal BigDecimal("12.5"), result[:transaction][:amount]
    assert_equal "expense", result[:transaction][:classification]
    entry = @transaction.entry.reload
    assert_equal BigDecimal("12.5"), entry.amount
    assert entry.locked?(:amount)
    assert_not entry.locked?(:date)
  end

  test "changes the date and amount together and returns both" do
    new_date = 2.days.ago.to_date

    result = @function.call("id" => @transaction.id, "date" => new_date.iso8601, "amount" => 8.4, "type" => "expense")

    assert_equal true, result[:success]
    assert_equal new_date, result[:transaction][:date]
    assert_equal BigDecimal("8.4"), result[:transaction][:amount]
    assert_equal "USD", result[:transaction][:currency]
    entry = @transaction.entry.reload
    assert_equal new_date, entry.date
    assert_equal BigDecimal("8.4"), entry.amount
  end

  test "derives the sign from type, and type alone changes the direction" do
    result = @function.call("id" => @transaction.id, "amount" => 30, "type" => "income")

    assert_equal true, result[:success]
    assert_equal "income", result[:transaction][:classification]
    assert_equal BigDecimal("-30"), @transaction.entry.reload.amount

    result = @function.call("id" => @transaction.id, "type" => "expense")

    assert_equal true, result[:success]
    assert_equal BigDecimal("30"), @transaction.entry.reload.amount
  end

  test "refuses an amount that changes the direction without type" do
    @transaction.entry.update!(amount: -40)

    result = @function.call("id" => @transaction.id, "amount" => 45, "notes" => "Should not be saved")

    assert_equal false, result[:success]
    assert_equal "type_required", result[:error]
    entry = @transaction.entry.reload
    assert_equal BigDecimal("-40"), entry.amount
    assert_nil entry.notes
  end

  test "rejects an invalid date, amount or type and saves nothing" do
    [
      [ { "date" => "13.12.2026" }, "invalid_date" ],
      [ { "date" => nil }, "invalid_date" ],
      [ { "amount" => "ten" }, "invalid_amount" ],
      [ { "amount" => "Infinity" }, "invalid_amount" ],
      [ { "amount" => 10, "type" => "refund" }, "invalid_type" ]
    ].each do |params, error|
      result = @function.call(params.merge("id" => @transaction.id, "notes" => "Should not be saved"))

      assert_equal false, result[:success], params.inspect
      assert_equal error, result[:error], params.inspect
    end

    entry = @transaction.entry.reload
    assert_equal 1.day.ago.to_date, entry.date
    assert_equal 10, entry.amount
    assert_nil entry.notes
  end

  test "syncs the account from the old date when the date moves later" do
    old_date = @transaction.entry.date
    Account.any_instance.expects(:sync_later).with(window_start_date: old_date).once

    result = @function.call("id" => @transaction.id, "date" => Date.current.iso8601)

    assert_equal true, result[:success]
  end

  test "syncs the account from the new date when the date moves earlier" do
    new_date = 10.days.ago.to_date
    Account.any_instance.expects(:sync_later).with(window_start_date: new_date).once

    result = @function.call("id" => @transaction.id, "date" => new_date.iso8601)

    assert_equal true, result[:success]
  end

  test "refuses to change the date or amount of a split transaction" do
    entry = @transaction.entry
    entry.split!([
      { name: "Part one", amount: 4, category_id: nil },
      { name: "Part two", amount: 6, category_id: nil }
    ])

    [ { "date" => 3.days.ago.to_date.iso8601 }, { "amount" => 12 }, { "type" => "income" } ].each do |params|
      result = @function.call(params.merge("id" => @transaction.id, "notes" => "Should not be saved"))

      assert_equal false, result[:success], params.inspect
      assert_equal "split_parent", result[:error], params.inspect
      assert_includes result[:message], "unsplit_transaction"
    end

    entry.reload
    assert_equal 1.day.ago.to_date, entry.date
    assert_equal 10, entry.amount
    assert_nil entry.notes
  end

  test "refuses to change the date or amount of a split part" do
    @transaction.entry.split!([
      { name: "Part one", amount: 4, category_id: nil },
      { name: "Part two", amount: 6, category_id: nil }
    ])
    part = @transaction.entry.child_entries.find_by!(name: "Part one")

    result = @function.call("id" => part.entryable_id, "amount" => 5)

    assert_equal false, result[:success]
    assert_equal "split_child", result[:error]
    assert_equal 4, part.reload.amount
  end

  test "refuses to change the date or amount of either side of a transfer" do
    [ transactions(:transfer_out), transactions(:transfer_in) ].each do |transaction|
      original_date = transaction.entry.date
      original_amount = transaction.entry.amount

      [ { "date" => 1.day.ago.to_date.iso8601 }, { "amount" => 150, "type" => "expense" } ].each do |params|
        result = @function.call(params.merge("id" => transaction.id))

        assert_equal false, result[:success], params.inspect
        assert_equal "transfer_leg", result[:error], params.inspect
        assert_includes result[:message], "unmatch_transfer"
      end

      transaction.entry.reload
      assert_equal original_date, transaction.entry.date
      assert_equal original_amount, transaction.entry.amount
    end
  end

  test "an unchanged date and amount sent with a note on a transfer side are no change" do
    transaction = transactions(:transfer_out)
    entry = transaction.entry

    result = @function.call("id" => transaction.id, "date" => entry.date.iso8601, "amount" => entry.amount.to_f,
                            "type" => "expense", "notes" => "Monthly card payment")

    assert_equal true, result[:success]
    assert_equal "Monthly card payment", entry.reload.notes
    assert_not entry.locked?(:date)
    assert_not entry.locked?(:amount)
  end

  test "re-checks for a transfer under the row lock before changing the amount" do
    counterpart = Entry.create!(account: accounts(:credit_card), name: "Card payment", date: 1.day.ago.to_date,
                                amount: -10, currency: "USD", entryable: Transaction.new).transaction
    stale = Transaction.find(@transaction.id)
    assert_nil stale.transfer
    Transfer.create!(outflow_transaction: @transaction, inflow_transaction: counterpart, status: "confirmed")
    @function.stubs(:find_transaction).returns(stale)

    result = @function.call("id" => @transaction.id, "amount" => 12)

    assert_equal false, result[:success]
    assert_equal "transfer_leg", result[:error]
    assert_equal 10, @transaction.entry.reload.amount
  end

  test "a type-only change keeps the amount committed before the row lock" do
    stale = Transaction.find(@transaction.id)
    stale.entry
    Entry.where(id: @transaction.entry.id).update_all(amount: 50)
    @function.stubs(:find_transaction).returns(stale)

    result = @function.call("id" => @transaction.id, "type" => "income")

    assert_equal true, result[:success]
    assert_equal BigDecimal("-50"), @transaction.entry.reload.amount
  end

  test "checks the direction against the amount committed before the row lock" do
    stale = Transaction.find(@transaction.id)
    stale.entry
    Entry.where(id: @transaction.entry.id).update_all(amount: -40)
    @function.stubs(:find_transaction).returns(stale)

    result = @function.call("id" => @transaction.id, "amount" => 12, "notes" => "Should not be saved")

    assert_equal false, result[:success]
    assert_equal "type_required", result[:error]
    entry = @transaction.entry.reload
    assert_equal BigDecimal("-40"), entry.amount
    assert_nil entry.notes
  end

  test "keeps the category lock when the amount, category and tags change in one call" do
    result = @function.call("id" => @transaction.id, "amount" => 12, "category_id" => categories(:subcategory).id,
                            "tag_ids" => [ tags(:one).id ])

    assert_equal true, result[:success]
    @transaction.reload
    assert @transaction.locked?(:category_id)
    assert @transaction.locked?(:tag_ids)
    assert @transaction.entry.locked?(:amount)
  end

  test "does not let read-write collaborators change the date or amount" do
    @transaction.entry.account.account_shares.find_by!(user: users(:family_member)).update!(permission: "read_write")
    function = Assistant::Function::UpdateTransaction.new(users(:family_member))

    [ { "date" => 3.days.ago.to_date.iso8601 }, { "amount" => 12 }, { "type" => "income" } ].each do |params|
      result = function.call(params.merge("id" => @transaction.id))

      assert_equal false, result[:success], params.inspect
      assert_equal "not_authorized", result[:error], params.inspect
    end

    entry = @transaction.entry.reload
    assert_equal 1.day.ago.to_date, entry.date
    assert_equal 10, entry.amount
  end

  test "a changed date and amount stay after the next provider import" do
    import = { external_id: "card_hold_1", amount: 60, currency: "USD", date: 4.days.ago.to_date,
               name: "Fuel station", source: "plaid" }
    adapter = Account::ProviderImportAdapter.new(accounts(:depository))
    transaction = adapter.import_transaction(**import).transaction

    result = @function.call("id" => transaction.id, "date" => 3.days.ago.to_date.iso8601, "amount" => 48.2)

    assert_equal true, result[:success]

    adapter.import_transaction(**import)

    entry = transaction.entry.reload
    assert_equal 3.days.ago.to_date, entry.date
    assert_equal BigDecimal("48.2"), entry.amount
  end

  test "keeps a bill payment's recorded amount and date when they change, as the transaction page does" do
    series = @user.family.recurring_transactions.create!(
      account: accounts(:depository), name: "Gym", amount: 10, currency: "USD",
      expected_day_of_month: 9, status: "active", manual: true, bill_type: "bill",
      last_occurrence_date: Date.current, next_expected_date: Date.current
    )
    series.recurring_occurrences.destroy_all
    due = 1.day.ago.to_date
    occurrence = series.recurring_occurrences.create!(
      family: @user.family, original_due_on: due, due_on: due,
      currency: "USD", expected_amount: 10, status: "scheduled"
    )
    allocation = occurrence.allocations.create!(entry: @transaction.entry, allocated_amount: 10, currency: "USD",
                                                source: "user_confirmed", state: "confirmed")

    result = @function.call("id" => @transaction.id, "amount" => 11, "date" => Date.current.iso8601)

    assert_equal true, result[:success]
    allocation.reload
    assert_equal @transaction.entry, allocation.entry
    assert_equal 10, allocation.allocated_amount
    assert_equal due, allocation.paid_on
  end

  private
    def investment_transaction(investment_activity_label: nil)
      Entry.create!(
        account: accounts(:investment),
        name: "Investment account row",
        date: Date.current,
        amount: -25,
        currency: "USD",
        entryable: Transaction.new(investment_activity_label: investment_activity_label)
      ).transaction
    end
end
