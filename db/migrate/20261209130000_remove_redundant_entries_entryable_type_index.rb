class RemoveRedundantEntriesEntryableTypeIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_entries_on_entryable_type"
  COVERING_INDEX_NAME = "index_entries_on_entryable_type_and_entryable_id"
  # A second copy of the composite index exists under this name on some
  # databases; only one of them is needed.
  DUPLICATE_INDEX_NAME = "index_entries_on_entryable"

  # The composite (entryable_type, entryable_id) index covers lookups by
  # entryable_type alone. It is rebuilt first when an interrupted concurrent
  # build left it INVALID or it is missing (e.g. after a pg_dump restore), so
  # the old index is never dropped without a usable replacement.
  def up
    add_valid_index COVERING_INDEX_NAME, [ :entryable_type, :entryable_id ]

    remove_index :entries, name: INDEX_NAME, if_exists: true, algorithm: :concurrently
    remove_index :entries, name: DUPLICATE_INDEX_NAME, if_exists: true, algorithm: :concurrently
  end

  # Keep a valid index, rebuild an INVALID leftover from an interrupted
  # concurrent build instead of skipping it. The duplicate isn't restored.
  def down
    add_valid_index INDEX_NAME, :entryable_type
  end

  private
    def add_valid_index(name, columns)
      return if valid_index_exists?(name)

      execute "DROP INDEX CONCURRENTLY IF EXISTS #{quote_table_name(name)}"
      add_index :entries, columns, name: name, algorithm: :concurrently
    end

    def valid_index_exists?(name)
      select_value(<<~SQL.squish) == true
        SELECT indisvalid FROM pg_index
        WHERE indexrelid = to_regclass(#{connection.quote(name)})
      SQL
    end
end
