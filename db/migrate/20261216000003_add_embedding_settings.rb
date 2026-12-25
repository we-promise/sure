# Embedding settings per model, and documents kept by the model that indexed them:
# - each model's search score threshold (0.3, the one every search used);
# - the identity of the embedding model and key a family's current store was made with, so a
#   changed model or key starts a new store and the older copies wait for the family's choice;
# - pgvector's one chunks table becomes the table for its vector size;
# - the Documents consent's `depends_on_vector_store` names both of what it covered, chunks to an
#   embedding model and whole documents to a vector store, so the upgrade asks no family again.
class AddEmbeddingSettings < ActiveRecord::Migration[8.1]
  LEGACY_TABLE = "vector_store_chunks".freeze

  def up
    add_column :ai_models, :search_threshold, :decimal, precision: 4, scale: 3, default: "0.3", null: false
    add_column :families, :vector_store_identity, :string

    rename_legacy_chunks_table
    execute <<~SQL
      UPDATE families
      SET ai_consents = jsonb_set(ai_consents, '{embed,sends}',
        (SELECT jsonb_agg(DISTINCT value) FROM jsonb_array_elements_text(
          (ai_consents #> '{embed,sends}') - 'depends_on_vector_store' || '["document_chunks", "whole_documents"]'::jsonb)))
      WHERE ai_consents #> '{embed,sends}' ? 'depends_on_vector_store'
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "documents are indexed with vectors of several sizes, which the earlier release can't read" if chunk_tables.many?

    execute <<~SQL
      UPDATE families
      SET ai_consents = jsonb_set(ai_consents, '{embed,sends}',
        (ai_consents #> '{embed,sends}') - 'document_chunks' - 'whole_documents' || '["depends_on_vector_store"]'::jsonb)
      WHERE ai_consents #> '{embed,sends}' ?| array['document_chunks', 'whole_documents']
    SQL
    remove_column :families, :vector_store_identity
    remove_column :ai_models, :search_threshold
    restore_legacy_chunks_table
  end

  private
    # Named by the size of its vectors, which its column fixes. Its indexes follow, so the names a
    # new table's indexes take stay free.
    def rename_legacy_chunks_table
      return unless table_exists?(LEGACY_TABLE)

      dimensions = select_value(<<~SQL).to_i
        SELECT atttypmod FROM pg_attribute
        WHERE attrelid = '#{LEGACY_TABLE}'::regclass AND attname = 'embedding' AND NOT attisdropped
      SQL
      return unless dimensions.positive?

      table = "#{LEGACY_TABLE}_#{dimensions}"
      return if table_exists?(table)

      rename_table LEGACY_TABLE, table
      rename_index table, "index_vector_store_chunks_on_store_file_chunk", "index_#{table}_on_store_file_chunk" if index_name_exists?(table, "index_vector_store_chunks_on_store_file_chunk")
    end

    def chunk_tables = select_values("SELECT tablename FROM pg_tables WHERE schemaname = current_schema() AND tablename ~ '^#{LEGACY_TABLE}_[0-9]+$'")

    # The code before this migration reads one table, so only a single size can go back.
    def restore_legacy_chunks_table
      table = chunk_tables.first
      return if table.nil? || table_exists?(LEGACY_TABLE)

      rename_table table, LEGACY_TABLE
      rename_index LEGACY_TABLE, "index_#{table}_on_store_file_chunk", "index_vector_store_chunks_on_store_file_chunk" if index_name_exists?(LEGACY_TABLE, "index_#{table}_on_store_file_chunk")
    end
end
