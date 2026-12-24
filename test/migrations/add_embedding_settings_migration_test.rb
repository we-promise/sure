require "test_helper"
require Rails.root.join("db/migrate/20261216000003_add_embedding_settings")

# Embedding settings per model and store identity, the chunks table named by its size, and a
# Documents consent that covers both stores, so the upgrade asks no household again.
class AddEmbeddingSettingsMigrationTest < ActiveSupport::TestCase
  setup do
    connection.remove_column :ai_models, :search_threshold
    connection.remove_column :families, :vector_store_identity
    AiModel.reset_column_information
    Family.reset_column_information
  end

  teardown do
    AiModel.reset_column_information
    Family.reset_column_information
  end

  test "the Documents consent's old manifest names both of what it covered" do
    family = families(:dylan_family)
    connection.execute(<<~SQL)
      UPDATE families SET ai_consents = '{"embed": {"sends": ["depends_on_vector_store", "search_query"], "by": null}}'::jsonb
      WHERE id = #{connection.quote(family.id)}
    SQL

    migrate

    assert_equal %w[document_chunks search_query whole_documents], family.reload.ai_consents.dig("embed", "sends").sort
    assert_equal 0.3, AiModel.first.search_threshold.to_f
  end

  test "the one chunks table is renamed by its vector size, and back on rollback" do
    skip "pgvector isn't installed here" unless connection.select_value("SELECT 1 FROM pg_available_extensions WHERE name = 'vector'")

    connection.enable_extension("vector")
    connection.create_table(:vector_store_chunks, id: :uuid) do |t|
      t.string :store_id, null: false
      t.column :embedding, "vector(3)", null: false
    end
    connection.add_index :vector_store_chunks, :store_id, unique: true, name: "index_vector_store_chunks_on_store_file_chunk"

    migrate

    assert_not connection.table_exists?(:vector_store_chunks)
    assert connection.table_exists?(:vector_store_chunks_3)
    assert connection.index_name_exists?(:vector_store_chunks_3, "index_vector_store_chunks_3_on_store_file_chunk")

    ActiveRecord::Migration.suppress_messages { AddEmbeddingSettings.new.migrate(:down) }
    assert connection.table_exists?(:vector_store_chunks)
    assert connection.index_name_exists?(:vector_store_chunks, "index_vector_store_chunks_on_store_file_chunk")
    connection.add_column :ai_models, :search_threshold, :decimal, precision: 4, scale: 3, default: "0.3", null: false
    connection.add_column :families, :vector_store_identity, :string
  end

  test "with vectors of several sizes the rollback is refused before it changes anything" do
    migrate
    [ 3, 4 ].each { |size| connection.create_table("vector_store_chunks_#{size}") { |t| t.string :store_id } }

    error = assert_raises(StandardError) { ActiveRecord::Migration.suppress_messages { AddEmbeddingSettings.new.migrate(:down) } }
    assert_match(/several sizes/, error.message)
    assert connection.column_exists?(:families, :vector_store_identity)
  end

  private
    def connection = ActiveRecord::Base.connection

    def migrate
      ActiveRecord::Migration.suppress_messages { AddEmbeddingSettings.new.migrate(:up) }
      AiModel.reset_column_information
      Family.reset_column_information
    end
end
