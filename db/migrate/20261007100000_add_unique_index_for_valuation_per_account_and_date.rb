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
    # Keeps one valuation per account and date and gives it the amount and
    # currency of the most recently updated row (the value the user saw last).
    # That is what Account::ReconciliationManager does without the race: a
    # reconciliation on a date that already has a valuation updates that
    # valuation's amount and currency and keeps its kind.
    #
    # Cached balances are not rebuilt here; they catch up on the account's
    # next sync.
    def remove_duplicate_valuations
      transaction do
        # LEFT JOIN: an entry whose valuation row is missing still counts in
        # DUPLICATE_GROUPS_SQL, so it has to be ranked too or the index build
        # below fails on it.
        #
        # One statement reads and locks the rows it ranks. A row committed after
        # it started isn't returned, so it is never deleted. A row changed
        # meanwhile is read as committed once locked and is dropped if it no
        # longer sits on a duplicated date.
        rows = select_all(<<~SQL.squish).to_a
          SELECT entries.id, entries.entryable_id, entries.account_id, entries.date,
                 entries.amount, entries.currency, entries.updated_at, entries.created_at,
                 valuations.kind
          FROM entries
          LEFT JOIN valuations ON valuations.id = entries.entryable_id
          WHERE entries.entryable_type = 'Valuation'
            AND (entries.account_id, entries.date) IN (#{DUPLICATE_GROUPS_SQL})
          ORDER BY entries.id
          FOR UPDATE OF entries
        SQL

        removed = rows.group_by { |row| [ row["account_id"], row["date"] ] }.values.flat_map do |group|
          # Newest first; sorted here because the locked values may differ from
          # the ones the database sorted by.
          group = group.sort_by { |row| [ row["updated_at"], row["created_at"], row["id"] ] }.reverse
          latest = group.first
          keeper = group.min_by.with_index { |row, position| [ KEEP_PRIORITY.fetch(row["kind"], 2), position ] }

          if keeper["id"] != latest["id"] && keeper.values_at("amount", "currency") != latest.values_at("amount", "currency")
            say "Valuation #{keeper["id"]}: #{keeper["amount"]} #{keeper["currency"]} -> #{latest["amount"]} #{latest["currency"]} (from #{latest["id"]})"
            execute(<<~SQL.squish)
              UPDATE entries
              SET amount = #{connection.quote(latest["amount"])},
                  currency = #{connection.quote(latest["currency"])},
                  updated_at = NOW()
              WHERE id = #{connection.quote(keeper["id"])}
            SQL
          end

          group - [ keeper ]
        end
        next if removed.empty?

        # Only rows still on the date they were ranked for are deleted, and a
        # valuation goes only together with its entry.
        conditions = removed.map do |row|
          "(id = #{connection.quote(row["id"])} AND account_id = #{connection.quote(row["account_id"])} AND date = #{connection.quote(row["date"])})"
        end
        deleted = select_rows("DELETE FROM entries WHERE #{conditions.join(" OR ")} RETURNING id, entryable_id")
        next if deleted.empty?

        execute "DELETE FROM valuations WHERE id IN (#{deleted.map { |row| connection.quote(row.last) }.join(", ")})"

        say "Removed #{deleted.size} duplicate valuation entries: #{deleted.map(&:first).join(", ")}"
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
