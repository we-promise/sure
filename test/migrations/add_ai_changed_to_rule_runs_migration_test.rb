# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261223000000_add_ai_changed_to_rule_runs")

# Up marks runs whose AI jobs already changed transactions, so an immediate
# run's pending toast survives the deploy. The schema changes roll back with
# the test's transaction.
class AddAiChangedToRuleRunsMigrationTest < ActiveSupport::TestCase
  teardown { RuleRun.reset_column_information }

  test "up marks runs whose AI jobs already changed transactions" do
    rule = families(:empty).rules.create!(
      name: "AI", resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "auto_categorize") ]
    )
    changed = create_run(rule, job_transactions_modified: 2)
    untouched = create_run(rule, job_transactions_modified: 0)

    migrate(:down)
    migrate(:up)

    assert_predicate changed.reload, :ai_changed?
    assert_not_predicate untouched.reload, :ai_changed?
  end

  test "down then up restores the column and its default" do
    before = column_shape

    migrate(:down)
    assert_nil column_shape
    migrate(:up)

    assert_equal before, column_shape
    assert_equal({ type: "boolean", default: "false", null: false }, before)
  end

  private
    def migrate(direction)
      ActiveRecord::Migration.suppress_messages { AddAiChangedToRuleRuns.new.migrate(direction) }
      RuleRun.reset_column_information
    end

    def column_shape
      column = ActiveRecord::Base.connection.columns(:rule_runs).find { |c| c.name == "ai_changed" }
      column && { type: column.sql_type, default: column.default, null: column.null }
    end

    def create_run(rule, job_transactions_modified:)
      rule.rule_runs.create!(
        rule_name: rule.name, execution_type: "scheduled", status: "pending",
        transactions_queued: 10, transactions_processed: 10, transactions_modified: 2,
        job_transactions_modified: job_transactions_modified,
        pending_jobs_count: 1, executed_at: Time.current
      )
    end
end
