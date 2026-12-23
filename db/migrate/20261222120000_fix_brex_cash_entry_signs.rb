# Brex's cash ledger is the account holder's view, money in positive, and its
# amounts were stored as they came. Sure stores money out as positive, so every
# cash deposit read as spending and every payment as income. The processor now
# negates them, but a sync only asks Brex for the days since the last one, so
# the older rows would keep the wrong sign.
#
# The amount alone cannot say whether a row was already corrected. The processor
# marks the cash rows it writes with extra.brex.amount_negated, and so does this
# migration: a marked row is left alone, which makes it safe to run more than once.
#
# An amount that is the user's stays theirs: entries they edited, entries owned
# by a CSV import, and entries whose amount or currency is locked are left.
#
# Two inverted cash rows can have been matched to each other as a transfer. Both
# are flipped, so its legs trade places. A transfer with only one inverted leg
# was matched on the wrong sign: once that leg is corrected, both sides move
# money the same way. Such a transfer is unlinked, confirmed or not, so no row
# is left behind with the old sign.
#
# Balances were derived from the wrong flows. They are rebuilt on the account's
# next sync, as in FixKrakenTradeEntrySigns; nothing is queued from here.
class FixBrexCashEntrySigns < ActiveRecord::Migration[8.1]
  # Cash rows that still carry Brex's sign and are not the user's.
  INVERTED_ROWS = <<~'SQL'
    SELECT entries.id AS entry_id, transactions.id AS transaction_id
    FROM entries
    JOIN transactions ON transactions.id = entries.entryable_id
    WHERE entries.entryable_type = 'Transaction'
      AND entries.source = 'brex'
      AND entries.external_id LIKE 'brex\_%'
      AND entries.user_modified = false
      AND entries.import_locked = false
      AND NOT COALESCE(entries.locked_attributes, '{}') ?| ARRAY['amount', 'currency']
      AND transactions.extra #>> '{brex,account_kind}' = 'cash'
      AND transactions.extra #> '{brex,amount_negated}' IS NULL
  SQL

  def up
    # Picked once, so both statements below work on the same rows even if a sync
    # still running the old code commits another one in between.
    ids = lock_inverted_rows
    return say "No inverted Brex cash entries found" if ids.empty?

    unlink_mismatched_transfers(ids)

    flipped = execute(<<~SQL).to_a
      WITH inverted AS (
        #{inverted_rows(ids)}
      ),
      turned_transfers AS (
        UPDATE transfers
        SET inflow_transaction_id = outflow_transaction_id,
            outflow_transaction_id = inflow_transaction_id
        WHERE inflow_transaction_id IN (SELECT transaction_id FROM inverted)
      ),
      turned_rejections AS (
        UPDATE rejected_transfers
        SET inflow_transaction_id = outflow_transaction_id,
            outflow_transaction_id = inflow_transaction_id
        WHERE inflow_transaction_id IN (SELECT transaction_id FROM inverted)
          AND outflow_transaction_id IN (SELECT transaction_id FROM inverted)
      ),
      marked AS (
        UPDATE transactions
        SET extra = jsonb_set(extra, '{brex,amount_negated}', 'true')
        WHERE id IN (SELECT transaction_id FROM inverted)
      )
      UPDATE entries
      SET amount = -amount, updated_at = CURRENT_TIMESTAMP
      WHERE id IN (SELECT entry_id FROM inverted)
      RETURNING account_id
    SQL

    accounts = flipped.map { |row| row["account_id"] }.uniq
    say "Flipped #{flipped.size} Brex cash entries across #{accounts.size} accounts; " \
        "their balance series are rebuilt on their next sync"
  end

  # The processor marks the rows it writes too, so the mark does not tell which
  # rows this migration flipped.
  def down
    raise ActiveRecord::IrreversibleMigration
  end

  private
    # Held until the migration commits. An edit in progress is waited for and
    # then seen by the statements that follow, so it is not flipped over.
    def lock_inverted_rows
      lock_their_transfers
      select_all(<<~SQL).map { |row| row["transaction_id"] }
        #{INVERTED_ROWS}
        FOR UPDATE OF entries, transactions
      SQL
    end

    # Taken before the legs, the order confirm! and an unlink use, so neither
    # deadlocks with this migration.
    def lock_their_transfers
      execute(<<~SQL)
        WITH inverted AS (
          #{INVERTED_ROWS}
        )
        SELECT id FROM transfers
        WHERE inflow_transaction_id IN (SELECT transaction_id FROM inverted)
          OR outflow_transaction_id IN (SELECT transaction_id FROM inverted)
        ORDER BY id
        FOR UPDATE
      SQL
    end

    def inverted_rows(ids)
      "#{INVERTED_ROWS} AND transactions.id IN (#{ids.map { |id| quote(id) }.join(', ')})"
    end

    # Destroyed through the model, which gives both legs their standalone kind
    # back. Fees can have been entered by the user, so they are detached first
    # and stay as ordinary transactions.
    def unlink_mismatched_transfers(transaction_ids)
      ids = select_values(<<~SQL)
        WITH inverted AS (
          #{inverted_rows(transaction_ids)}
        )
        SELECT id FROM transfers
        WHERE (inflow_transaction_id IN (SELECT transaction_id FROM inverted))
          <> (outflow_transaction_id IN (SELECT transaction_id FROM inverted))
      SQL

      Transfer.where(id: ids).to_a.each do |transfer|
        legs = [ transfer.inflow_transaction_id, transfer.outflow_transaction_id ]
        Transaction.where(transfer_id: transfer.id).update_all(transfer_id: nil)
        transfer.destroy!
        # The legs' kinds changed, and cached totals are keyed on this timestamp.
        Entry.where(entryable_type: "Transaction", entryable_id: legs).update_all(updated_at: Time.current)
      end

      say "Unlinked #{ids.size} transfers matched on Brex's sign" if ids.any?
    end
end
