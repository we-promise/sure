require "test_helper"
require Rails.root.join("db/migrate/20261205005000_consolidate_ai_plumbing")
require Rails.root.join("db/migrate/20261217000004_add_serving_route_to_recurring_transaction_suggestions")

class ConsolidateAiPlumbingMigrationTest < ActiveSupport::TestCase
  teardown do
    ActiveRecord::Base.descendants.each(&:reset_column_information)
    ActiveRecord::Base.connection.clear_cache!
  end

  test "the entire upgrade rolls back and restores the same schema" do
    before = schema_dump
    migration = ConsolidateAiPlumbing.new
    later = AddServingRouteToRecurringTransactionSuggestions.new   # alters a table this one creates, so it's undone first

    ActiveRecord::Migration.suppress_messages { [ later, migration ].each { _1.migrate(:down) } }
    connection = ActiveRecord::Base.connection
    assert connection.table_exists?(:categorization_comparisons)
    assert_not connection.table_exists?(:ai_comparisons)
    assert_not connection.index_exists?(:categorization_comparisons, :family_id, name: "index_categorization_comparisons_on_family_id")
    assert connection.index_exists?(:categorization_comparisons, %i[family_id agreed created_at])
    assert connection.index_exists?(:categorization_comparisons, :transaction_id)
    assert connection.column_exists?(:family_documents, :account_statement_id)
    assert_not connection.column_exists?(:imports, :claim)

    ActiveRecord::Migration.suppress_messages { [ migration, later ].each { _1.migrate(:up) } }
    assert_equal before, schema_dump
  end

  test "rollback and reapply preserve a statement document account and metadata" do
    account = accounts(:connected)
    statement = AccountStatement.create_from_upload!(
      family: account.family, account: account,
      file: uploaded_file(filename: "statement.pdf", content_type: "application/pdf", content: "%PDF-1.4 Statement")
    )
    metadata = { "account_statement_id" => statement.id, "type" => "account_statement", "note" => "keep me" }
    document = account.family.family_documents.create!(
      filename: "statement.pdf", file_size: 18, status: "ready",
      provider_file_id: "file-roundtrip", account_id: account.id, metadata: metadata
    )

    ActiveRecord::Migration.suppress_messages do
      ConsolidateAiPlumbing.new.migrate(:down)
      ConsolidateAiPlumbing.new.migrate(:up)
    end

    assert_equal account.id, document.reload.account_id
    assert_equal metadata, document.metadata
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
