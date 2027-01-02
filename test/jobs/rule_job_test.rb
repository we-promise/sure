require "test_helper"

class RuleJobTest < ActiveJob::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Rule job test", balance: 1000, currency: "USD", accountable: Depository.new)
    @food_and_dining = @family.categories.create!(name: "Food & Dining")
    @groceries = @family.categories.create!(name: "Groceries")
  end

  test "records manually locked matching transactions as blocked" do
    20.times do |index|
      create_transaction(
        account: @account,
        name: "Whole Foods #{index}",
        date: Date.current - index.days
      )
    end

    manually_locked_transactions = @family.transactions
                                            .joins(:entry)
                                            .where("entries.name LIKE ?", "Whole Foods%")
                                            .order("entries.date DESC")
                                            .limit(10)

    manually_locked_transactions.each do |transaction|
      transaction.update!(category: @groceries)
      transaction.lock_attr!(:category_id)
      transaction.entry.mark_user_modified!
    end

    rule = @family.rules.create!(
      name: "Whole Foods Testing",
      resource_type: "transaction",
      effective_date: 1.year.ago.to_date,
      conditions: [
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods")
      ],
      actions: [
        Rule::Action.new(action_type: "set_transaction_category", value: @food_and_dining.id)
      ]
    )

    RuleJob.perform_now(rule)

    rule_run = rule.rule_runs.order(:created_at).last
    assert_equal 20, rule_run.transactions_queued
    assert_equal 20, rule_run.transactions_processed
    assert_equal 10, rule_run.transactions_modified
    assert_equal 10, rule_run.transactions_blocked
  end

  test "captures a debug log entry when the rule run raises" do
    rule = @family.rules.create!(
      name: "Failing rule",
      resource_type: "transaction",
      effective_date: 1.year.ago.to_date,
      conditions: [
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods")
      ],
      actions: [
        Rule::Action.new(action_type: "set_transaction_category", value: @food_and_dining.id)
      ]
    )

    error = RuntimeError.new("boom")
    Rule.any_instance.stubs(:apply).raises(error)

    assert_difference "DebugLogEntry.count", 1 do
      assert_raises(RuntimeError) { RuleJob.perform_now(rule) }
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "rule_run", entry.category
    assert_equal "error", entry.level
    assert_equal "Rule::Runner", entry.source
    assert_equal @family, entry.family
    assert_equal rule.id, entry.metadata["rule_id"]
    assert_equal "RuntimeError", entry.metadata["error_class"]

    rule_run = rule.rule_runs.order(:created_at).last
    assert_equal "failed", rule_run.status
  end

  test "a failing rule above is recorded but does not fail the job" do
    create_transaction(account: @account, name: "Whole Foods")
    above = @family.rules.create!(
      name: "Above", resource_type: "transaction", active: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries.id) ]
    )
    above.actions.first.update_column(:action_type, "unknown_action")
    rule = @family.rules.create!(
      name: "Applied", resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @food_and_dining.id) ]
    )

    assert_nothing_raised { RuleJob.perform_now(rule) }

    assert_equal "failed", above.rule_runs.last.status
    assert_equal "success", rule.rule_runs.last.status
  end

  test "fails the job when the applied rule fails" do
    rule = @family.rules.create!(
      name: "Applied", resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @food_and_dining.id) ]
    )
    rule.actions.first.update_column(:action_type, "unknown_action")

    assert_raises(Rule::Registry::UnsupportedActionError) { RuleJob.perform_now(rule) }
  end

  test "a pattern Postgres rejects is recorded but does not fail the job" do
    Rule::SafeRegex.stubs(:error_for).returns(nil)
    rule = @family.rules.create!(
      name: "Rejected", resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "matches_regex", value: "(") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @food_and_dining.id) ]
    )

    assert_difference -> { DebugLogEntry.where(category: "rule_run").count }, 1 do
      assert_nothing_raised { RuleJob.perform_now(rule) }
    end

    assert_equal rule.id, DebugLogEntry.where(category: "rule_run").order(:created_at).last.metadata["rule_id"]
    rule_run = rule.rule_runs.sole
    assert_equal "failed", rule_run.status
    assert_match "InvalidRegularExpression", rule_run.error_message
  end

  test "a database error other than a rejected pattern still fails the job" do
    rule = @family.rules.create!(
      name: "Connection lost", resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @food_and_dining.id) ]
    )
    Rule.any_instance.stubs(:matching_scope).raises(ActiveRecord::StatementInvalid.new("connection lost"))

    assert_raises(ActiveRecord::StatementInvalid) { RuleJob.perform_now(rule) }
  end

  # A Sidekiq worker can run the rule's AI job, and fail the run, before the runner reloads it, so
  # the run comes back failed with no error of the runner's own.
  test "an AI job that already failed the run fails the run, not the job" do
    use_ai_routes
    create_transaction(account: @account, name: "Whole Foods")
    rule = @family.rules.create!(
      name: "AI", resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "auto_categorize") ]
    )
    assert_nothing_raised { perform_with_ai_job_failing_the_run(rule) }

    assert_equal "failed", rule.rule_runs.sole.status
  end

  test "a failing rule above doesn't fail the job when an AI job already failed the applied rule's run" do
    use_ai_routes
    create_transaction(account: @account, name: "Whole Foods")
    above = @family.rules.create!(
      name: "Above", resource_type: "transaction", active: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries.id) ]
    )
    above.actions.first.update_column(:action_type, "unknown_action")
    rule = @family.rules.create!(
      name: "AI", resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "auto_categorize") ]
    )
    assert_nothing_raised { perform_with_ai_job_failing_the_run(rule) }

    assert_equal "failed", above.rule_runs.sole.status
    assert_equal "failed", rule.rule_runs.sole.status
  end

  private

    def perform_with_ai_job_failing_the_run(rule)
      fail_run = ->(_job) { RuleRun.find_by!(rule:).fail_job!(error: Ai::Error::Refused.new("refused"), source: "test") }
      Ai::GenerationJob.stub(:enqueue_step, fail_run) { RuleJob.perform_now(rule) }
    end
end
