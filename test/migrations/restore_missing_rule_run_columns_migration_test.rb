# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261205004900_restore_missing_rule_run_columns")
require Rails.root.join("db/migrate/20261205005000_consolidate_ai_plumbing")

class RestoreMissingRuleRunColumnsMigrationTest < ActiveSupport::TestCase
  setup do
    @run = rules(:one).rule_runs.create!(
      rule_name: "Groceries", execution_type: "scheduled", status: "pending",
      transactions_queued: 4, transactions_modified: 2, pending_jobs_count: 1, executed_at: Time.current
    )
  end

  teardown { RuleRun.reset_column_information }

  test "the AI backfill succeeds on a database missing all three columns" do
    upgrade_without :rule_name, :transactions_queued, :pending_jobs_count

    assert_nil @run.rule_name
    assert_equal 0, @run.transactions_queued
    assert_equal 0, @run.pending_jobs_count
    assert_equal 2, @run.transactions_modified
    assert_equal 0, @run.job_transactions_modified
  end

  test "the backfill uses existing pending job counts on a partially repaired database" do
    upgrade_without :transactions_queued

    assert_equal "Groceries", @run.rule_name
    assert_equal 0, @run.transactions_queued
    assert_equal 1, @run.pending_jobs_count
    assert_equal 2, @run.job_transactions_modified
  end

  test "up and down preserve existing rule names and counts" do
    migration = RestoreMissingRuleRunColumns.new
    ActiveRecord::Migration.suppress_messages do
      migration.migrate(:up)
      migration.migrate(:down)
    end

    RuleRun.reset_column_information
    assert_equal "Groceries", @run.reload.rule_name
    assert_equal 4, @run.transactions_queued
    assert_equal 1, @run.pending_jobs_count
  end

  private
    def upgrade_without(*columns)
      backfill = ConsolidateAiPlumbing::AddJobTransactionsModifiedToRuleRuns.new
      ActiveRecord::Migration.suppress_messages do
        backfill.migrate(:down)
        RuleRun.connection.remove_columns :rule_runs, *columns
        RestoreMissingRuleRunColumns.new.migrate(:up)
        backfill.migrate(:up)
      end
      RuleRun.reset_column_information
      @run.reload
    end
end
