require "test_helper"
require Rails.root.join("db/migrate/20261205005000_consolidate_ai_plumbing")

class ConsolidateAiPlumbingMigrationTest < ActiveSupport::TestCase
  teardown do
    ActiveRecord::Base.descendants.each(&:reset_column_information)
    ActiveRecord::Base.connection.clear_cache!
  end

  test "the entire upgrade rolls back and restores the same schema" do
    before = schema_dump
    migration = ConsolidateAiPlumbing.new

    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    connection = ActiveRecord::Base.connection
    assert connection.table_exists?(:categorization_comparisons)
    assert_not connection.table_exists?(:ai_comparisons)
    assert connection.column_exists?(:family_documents, :account_statement_id)
    assert_not connection.column_exists?(:imports, :claim)

    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    assert_equal before, schema_dump
  end

  private
    def schema_dump
      stream = StringIO.new
      ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, stream)
      # PostgreSQL appends recreated columns; their physical order is not schema behavior.
      stream.string.gsub(/(  create_table .*? do \|t\|\n)(.*?)(  end)/m) do
        "#{Regexp.last_match(1)}#{Regexp.last_match(2).lines.sort.join}#{Regexp.last_match(3)}"
      end
    end
end
