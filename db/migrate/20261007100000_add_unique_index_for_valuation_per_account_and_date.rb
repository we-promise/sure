class AddUniqueIndexForValuationPerAccountAndDate < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_entries_on_account_and_date_for_valuations"

  DUPLICATE_GROUPS_SQL = <<~SQL.squish
    SELECT account_id, date FROM entries
    WHERE entryable_type = 'Valuation'
    GROUP BY account_id, date
    HAVING COUNT(*) > 1
  SQL

  # Anchors are what OpeningBalanceManager and CurrentBalanceManager look
  # up, so a duplicated date keeps its anchor row. The opening anchor wins
  # over a current anchor because a provider's next sync writes the current
  # anchor again, while nothing recreates a lost opening balance.
  KEEP_PRIORITY = { "opening_anchor" => 0, "current_anchor" => 1 }.freeze

  def up
    # index_exists? alone isn't enough: CREATE INDEX CONCURRENTLY leaves an
    # INVALID index behind if it's interrupted (e.g. a deploy killed
    # mid-build), and index_exists? still reports that catalog entry as
    # present - short-circuiting here would record this migration as
    # applied while the constraint is actually missing/broken.
    return if valid_index_exists?

    # Clean up any leftover invalid index from a previous failed attempt so
    # the rebuild below doesn't fail with "relation already exists".
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{INDEX_NAME}"

    # Business rule already enforced in application code
    # (Account::ReconciliationManager#prepare_reconciliation reuses the
    # existing valuation for a date instead of building a new one), but not
    # backed by the database: two concurrent reconciliation requests for the
    # same account+date can both pass that check before either saves,
    # producing two valuation entries for the same date. This index makes
    # the existing business rule authoritative at the DB level, the same way
    # index_entries_on_account_source_and_external_id already does for
    # provider-sourced entries.
    #
    # An installation hit by that race already has duplicate (account_id,
    # date) valuations, and PostgreSQL can't build a unique index on top of
    # them. Aborting here would stop a self-hosted upgrade at boot, so each
    # duplicated date is collapsed to one valuation instead. See
    # #remove_duplicate_valuations for which row stays.
    remove_duplicate_valuations

    add_index :entries, [ :account_id, :date ],
              unique: true,
              where: "(entryable_type = 'Valuation')",
              name: INDEX_NAME,
              algorithm: :concurrently
  end

  def down
    remove_index :entries, name: INDEX_NAME, if_exists: true, algorithm: :concurrently
  end

  private
    # Keeps one valuation per account and date and gives it the amount of the
    # most recently updated row (the value the user saw last). That is what
    # Account::ReconciliationManager does without the race: a reconciliation
    # on a date that already has a valuation updates that valuation's amount
    # and keeps its kind.
    def remove_duplicate_valuations
      transaction do
        # Lock first, then rank in a separate statement. Under READ COMMITTED
        # that statement reads each row as committed once it is locked, so a
        # valuation moved to another date in the meantime no longer counts as
        # a duplicate and is never deleted.
        execute(<<~SQL.squish)
          SELECT id FROM entries
          WHERE entryable_type = 'Valuation'
            AND (account_id, date) IN (#{DUPLICATE_GROUPS_SQL})
          ORDER BY id
          FOR UPDATE
        SQL

        rows = select_all(<<~SQL.squish).to_a
          SELECT entries.id, entries.entryable_id, entries.account_id, entries.date,
                 entries.amount, valuations.kind
          FROM entries
          JOIN valuations ON valuations.id = entries.entryable_id
          WHERE entries.entryable_type = 'Valuation'
            AND (entries.account_id, entries.date) IN (#{DUPLICATE_GROUPS_SQL})
          ORDER BY entries.account_id, entries.date,
                   entries.updated_at DESC, entries.created_at DESC, entries.id DESC
        SQL
        next if rows.empty?

        removed = rows.group_by { |row| [ row["account_id"], row["date"] ] }.values.flat_map do |group|
          latest = group.first
          keeper = group.min_by.with_index { |row, position| [ KEEP_PRIORITY.fetch(row["kind"], 2), position ] }

          if keeper["id"] != latest["id"] && keeper["amount"] != latest["amount"]
            execute(<<~SQL.squish)
              UPDATE entries SET amount = #{connection.quote(latest["amount"])}, updated_at = NOW()
              WHERE id = #{connection.quote(keeper["id"])}
            SQL
          end

          group - [ keeper ]
        end

        entry_ids = removed.map { |row| row["id"] }
        valuation_ids = removed.map { |row| row["entryable_id"] }
        execute "DELETE FROM entries WHERE id IN (#{entry_ids.map { |id| connection.quote(id) }.join(", ")})"
        execute "DELETE FROM valuations WHERE id IN (#{valuation_ids.map { |id| connection.quote(id) }.join(", ")})"

        say "Removed #{entry_ids.size} duplicate valuation entries: #{entry_ids.join(", ")}"
      end
    end

    # Checks the index on the entries table this migration runs against, so an
    # index of the same name in another schema doesn't count.
    def valid_index_exists?
      select_value(<<~SQL.squish) == true
        SELECT pg_index.indisvalid FROM pg_index
        JOIN pg_class ON pg_class.oid = pg_index.indexrelid
        WHERE pg_class.relname = #{connection.quote(INDEX_NAME)}
          AND pg_index.indrelid = 'entries'::regclass
      SQL
    end
end
