class AddUniqueSampleIndexToEvalResults < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_eval_results_on_eval_run_id_and_eval_sample_id"

  # A run scores a sample once, but the old categorization path could record a
  # usable row and then an error row for the same sample when recording failed
  # partway through a batch. Keep the usable row before the unique index refuses
  # the duplicates; otherwise the migration (and the web process's db:prepare)
  # would abort on an affected database.
  def up
    remove_duplicate_results
    add_valid_index
  end

  def down
    remove_index :eval_results, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
  end

  private
    def remove_duplicate_results
      execute <<~SQL.squish
        DELETE FROM eval_results
        WHERE id IN (
          SELECT id
          FROM (
            SELECT id, ROW_NUMBER() OVER (
              PARTITION BY eval_run_id, eval_sample_id
              ORDER BY (metadata->>'error' IS NULL) DESC, created_at, id
            ) AS position
            FROM eval_results
          ) ranked
          WHERE position > 1
        )
      SQL
    end

    # CREATE INDEX CONCURRENTLY leaves an INVALID index behind when it is
    # interrupted. `if_not_exists` would skip that name on retry and mark the
    # migration done with an index PostgreSQL never uses, so only a valid,
    # unique index counts and an invalid leftover is dropped and rebuilt.
    def add_valid_index
      return if valid_unique_index?

      execute "DROP INDEX CONCURRENTLY IF EXISTS #{quote_table_name(INDEX_NAME)}"
      add_index :eval_results, [ :eval_run_id, :eval_sample_id ],
        name: INDEX_NAME,
        unique: true,
        algorithm: :concurrently
    end

    def valid_unique_index?
      select_value(<<~SQL.squish) == true
        SELECT pg_index.indisvalid AND pg_index.indisunique
        FROM pg_index
        JOIN pg_class ON pg_class.oid = pg_index.indexrelid
        WHERE pg_class.relname = #{quote(INDEX_NAME)}
      SQL
    end
end
