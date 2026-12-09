# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261209130000_remove_redundant_entries_entryable_type_index")

# The single-column entryable_type index may only go once the composite
# (entryable_type, entryable_id) index covers it, and a rollback has to leave a
# usable index even after an interrupted concurrent build.
class RemoveRedundantEntriesEntryableTypeIndexMigrationTest < ActiveSupport::TestCase
  # CONCURRENTLY can't run inside the transaction each test is otherwise
  # wrapped in. Every test leaves the schema as the migration's `up` does.
  self.use_transactional_tests = false

  MIGRATION = RemoveRedundantEntriesEntryableTypeIndex

  teardown do
    connection.execute("DROP INDEX IF EXISTS #{MIGRATION::COVERING_INDEX_NAME}") unless valid_index?(MIGRATION::COVERING_INDEX_NAME)
    connection.add_index :entries, [ :entryable_type, :entryable_id ], name: MIGRATION::COVERING_INDEX_NAME, if_not_exists: true
    run_migration(:up)
  end

  test "up drops the type-only index and the duplicate composite index" do
    run_migration(:down)
    connection.add_index :entries, [ :entryable_type, :entryable_id ], name: MIGRATION::DUPLICATE_INDEX_NAME
    assert valid_index?(MIGRATION::INDEX_NAME), "precondition: the type-only index is back"

    run_migration(:up)

    assert_not index_named?(MIGRATION::INDEX_NAME)
    assert_not index_named?(MIGRATION::DUPLICATE_INDEX_NAME)
    assert valid_index?(MIGRATION::COVERING_INDEX_NAME)
  end

  test "up keeps the type-only index while the composite index is invalid" do
    run_migration(:down)
    connection.execute(
      "UPDATE pg_index SET indisvalid = false " \
      "WHERE indexrelid = #{connection.quote(MIGRATION::COVERING_INDEX_NAME)}::regclass"
    )

    error = assert_raises(StandardError) { run_migration(:up) }

    assert_match MIGRATION::COVERING_INDEX_NAME, error.message
    assert valid_index?(MIGRATION::INDEX_NAME), "the type-only index must survive"
  end

  test "down rebuilds an invalid leftover of the type-only index" do
    connection.add_index :entries, :entryable_type, name: MIGRATION::INDEX_NAME
    connection.execute(
      "UPDATE pg_index SET indisvalid = false " \
      "WHERE indexrelid = #{connection.quote(MIGRATION::INDEX_NAME)}::regclass"
    )
    assert_not valid_index?(MIGRATION::INDEX_NAME), "precondition: the leftover is invalid"

    run_migration(:down)

    assert valid_index?(MIGRATION::INDEX_NAME), "the invalid leftover was accepted instead of rebuilt"
  end

  private
    def connection = ActiveRecord::Base.connection

    def valid_index?(name)
      connection.select_value(<<~SQL.squish) == true
        SELECT indisvalid FROM pg_index
        WHERE indexrelid = to_regclass(#{connection.quote(name)})
      SQL
    end

    def index_named?(name)
      connection.select_value("SELECT to_regclass(#{connection.quote(name)}) IS NOT NULL")
    end

    def run_migration(direction)
      ActiveRecord::Migration.suppress_messages { MIGRATION.new.public_send(direction) }
    end
end
