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
# are flipped, so its legs trade places. When only one leg of a transfer can be
# flipped, that would leave both legs on the same side, so the row is left.
#
# Balances were derived from the wrong flows. They are rebuilt on the account's
# next sync, as in FixKrakenTradeEntrySigns; nothing is queued from here.
class FixBrexCashEntrySigns < ActiveRecord::Migration[8.1]
  def up
    flipped = execute(<<~'SQL').to_a
      WITH inverted AS (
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
      ),
      flippable AS (
        SELECT * FROM inverted
        WHERE NOT EXISTS (
          SELECT 1 FROM transfers
          WHERE inverted.transaction_id IN (transfers.inflow_transaction_id, transfers.outflow_transaction_id)
            AND NOT (
              transfers.inflow_transaction_id IN (SELECT transaction_id FROM inverted)
              AND transfers.outflow_transaction_id IN (SELECT transaction_id FROM inverted)
            )
        )
      ),
      turned_transfers AS (
        UPDATE transfers
        SET inflow_transaction_id = outflow_transaction_id,
            outflow_transaction_id = inflow_transaction_id
        WHERE inflow_transaction_id IN (SELECT transaction_id FROM flippable)
      ),
      turned_rejections AS (
        UPDATE rejected_transfers
        SET inflow_transaction_id = outflow_transaction_id,
            outflow_transaction_id = inflow_transaction_id
        WHERE inflow_transaction_id IN (SELECT transaction_id FROM flippable)
          AND outflow_transaction_id IN (SELECT transaction_id FROM flippable)
      ),
      marked AS (
        UPDATE transactions
        SET extra = jsonb_set(extra, '{brex,amount_negated}', 'true')
        WHERE id IN (SELECT transaction_id FROM flippable)
      )
      UPDATE entries
      SET amount = -amount
      WHERE id IN (SELECT entry_id FROM flippable)
      RETURNING account_id
    SQL

    return say "No inverted Brex cash entries found" if flipped.empty?

    accounts = flipped.map { |row| row["account_id"] }.uniq
    say "Flipped #{flipped.size} Brex cash entries across #{accounts.size} accounts; " \
        "their balance series are rebuilt on their next sync"
  end

  # The processor marks the rows it writes too, so the mark does not tell which
  # rows this migration flipped.
  def down
    raise ActiveRecord::IrreversibleMigration
  end
end
