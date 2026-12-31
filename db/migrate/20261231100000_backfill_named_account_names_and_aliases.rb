# Completes what BackfillNamedAccountOnReleasedTransferLegs recorded, for the
# names it left out:
#
# * A transaction's recorded account applies while the transaction keeps the
#   name it was recorded with (Transaction::RECORDED_NAME_STILL_CURRENT_SQL);
#   one recorded without that name is given the transaction's current one.
# * A leg of a confirmed transfer whose kind is outside the transfer kinds
#   (set to one-time, or back to standard, before Transaction::Transferable
#   recorded it on that change) keeps the account on the other side, read
#   from the transfer.
# * A released leg whose name a bank wrote in capitals ("TRANSFER TO
#   SAVINGS"), which the first backfill compared with account names letter
#   for letter.
# * A series keeps the account of its name, or of the name it was detected
#   with, which it keeps in matcher_hints["detected_name"] when it is renamed.
# * Each bank text a series learned keeps its own account
#   (RecurringTransaction#alias_named_account).
#
# Without a transfer, the account is found by the name itself, and only where
# what follows the generated prefix is the name of one other account in the
# family, ignoring letter case. Who could open an account deleted before this
# ran is not known, so such names stay hidden from everyone. Every statement
# leaves alone what is already recorded, so the migration can run again.
class BackfillNamedAccountNamesAndAliases < ActiveRecord::Migration[8.1]
  GENERATED_NAME = "^(?:Transfer fee — )?(?:Transfer|Payment) (?:to|from) (.+)$"
  # Transaction::TRANSFER_KINDS as of this migration.
  TRANSFER_KINDS = %w[funds_movement cc_payment loan_payment investment_contribution].freeze

  def up
    execute <<~SQL.squish
      UPDATE transactions
      SET extra = jsonb_set(transactions.extra, '{named_account,name}', to_jsonb(entries.name)),
          updated_at = clock_timestamp()
      FROM entries
      WHERE entries.entryable_type = 'Transaction' AND entries.entryable_id = transactions.id
        AND jsonb_typeof(transactions.extra -> 'named_account') = 'object'
        AND NOT (transactions.extra -> 'named_account' ? 'name')
    SQL

    record_on_transactions <<~SQL
      SELECT legs.leg_id AS id, other.id AS account_id, other.name AS account_name
      FROM (
        SELECT inflow_transaction_id AS leg_id, outflow_transaction_id AS other_id FROM transfers WHERE status = 'confirmed'
        UNION ALL
        SELECT outflow_transaction_id, inflow_transaction_id FROM transfers WHERE status = 'confirmed'
      ) AS legs
      JOIN transactions ON transactions.id = legs.leg_id
      JOIN entries other_entry ON other_entry.entryable_type = 'Transaction' AND other_entry.entryable_id = legs.other_id
      JOIN accounts other ON other.id = other_entry.account_id
      WHERE transactions.kind NOT IN (#{transfer_kinds})
    SQL

    record_on_transactions <<~SQL
      SELECT transactions.id, MIN(other.id::text)::uuid AS account_id, MIN(other.name) AS account_name
      FROM transactions
      JOIN entries ON entries.entryable_type = 'Transaction' AND entries.entryable_id = transactions.id
      JOIN accounts own ON own.id = entries.account_id
      JOIN accounts other ON other.family_id = own.family_id AND other.id <> own.id
        AND #{names_account("entries.name")}
      WHERE transactions.kind NOT IN (#{transfer_kinds})
        AND transactions.transfer_id IS NULL
        AND NOT EXISTS (
          SELECT 1 FROM transfers
          WHERE transfers.inflow_transaction_id = transactions.id OR transfers.outflow_transaction_id = transactions.id
        )
      GROUP BY transactions.id
      HAVING COUNT(*) = 1
    SQL

    execute <<~SQL.squish
      WITH named AS (
        SELECT recurring_transactions.id, MIN(other.id::text)::uuid AS account_id, MIN(other.name) AS account_name
        FROM recurring_transactions
        CROSS JOIN LATERAL (VALUES
          (recurring_transactions.name),
          (CASE WHEN jsonb_typeof(recurring_transactions.matcher_hints) = 'object'
                THEN recurring_transactions.matcher_hints ->> 'detected_name' END)
        ) AS candidate(name)
        JOIN accounts other ON other.family_id = recurring_transactions.family_id
          AND other.id IS DISTINCT FROM recurring_transactions.account_id
          AND #{names_account("candidate.name")}
        WHERE recurring_transactions.destination_account_id IS NULL
          AND recurring_transactions.named_account = '{}'::jsonb
        GROUP BY recurring_transactions.id
        HAVING COUNT(DISTINCT other.id) = 1
      )
      UPDATE recurring_transactions
      SET named_account = jsonb_build_object('account_id', named.account_id, 'account_name', named.account_name),
          updated_at = clock_timestamp()
      FROM named
      WHERE recurring_transactions.id = named.id
    SQL

    execute <<~SQL.squish
      WITH named AS (
        SELECT recurring_transactions.id, alias.name AS alias_name,
               MIN(other.id::text)::uuid AS account_id, MIN(other.name) AS account_name
        FROM recurring_transactions
        CROSS JOIN LATERAL jsonb_array_elements_text(
          CASE WHEN jsonb_typeof(recurring_transactions.matcher_hints -> 'name_aliases') = 'array'
               THEN recurring_transactions.matcher_hints -> 'name_aliases' ELSE '[]'::jsonb END
        ) AS alias(name)
        JOIN accounts other ON other.family_id = recurring_transactions.family_id
          AND other.id IS DISTINCT FROM recurring_transactions.account_id
          AND #{names_account("alias.name")}
        WHERE recurring_transactions.destination_account_id IS NULL
          AND jsonb_typeof(recurring_transactions.matcher_hints) = 'object'
          AND NOT COALESCE(recurring_transactions.matcher_hints -> 'alias_named_accounts' ? alias.name, FALSE)
        GROUP BY recurring_transactions.id, alias.name
        HAVING COUNT(*) = 1
      ),
      by_series AS (
        SELECT id, jsonb_object_agg(alias_name, jsonb_build_object('account_id', account_id, 'account_name', account_name)) AS accounts
        FROM named
        GROUP BY id
      )
      UPDATE recurring_transactions
      SET matcher_hints = jsonb_set(
            recurring_transactions.matcher_hints, '{alias_named_accounts}',
            CASE WHEN jsonb_typeof(recurring_transactions.matcher_hints -> 'alias_named_accounts') = 'object'
                 THEN recurring_transactions.matcher_hints -> 'alias_named_accounts' ELSE '{}'::jsonb END || by_series.accounts
          ),
          updated_at = clock_timestamp()
      FROM by_series
      WHERE recurring_transactions.id = by_series.id
    SQL
  end

  # The recorded accounts only keep names from being shown; nothing to undo.
  def down
  end

  private
    def transfer_kinds
      TRANSFER_KINDS.map { |kind| connection.quote(kind) }.join(", ")
    end

    # Whether +name_sql+ is a generated name whose tail is the name of the
    # account joined as +other+, ignoring letter case.
    def names_account(name_sql)
      "LOWER(other.name) = LOWER((regexp_match(#{name_sql}, #{connection.quote(GENERATED_NAME)}, 'i'))[1])"
    end

    # Records on each transaction +named_sql+ selects (id, account_id,
    # account_name) that account, with the transaction's name, unless it has
    # one recorded already, and touches its entry so entry-keyed caches
    # rebuild.
    def record_on_transactions(named_sql)
      execute <<~SQL.squish
        WITH named AS (#{named_sql}),
        recorded AS (
          UPDATE transactions
          SET extra = transactions.extra || jsonb_build_object(
                'named_account', jsonb_build_object('account_id', named.account_id, 'account_name', named.account_name, 'name', entries.name)
              ),
              updated_at = clock_timestamp()
          FROM named, entries
          WHERE transactions.id = named.id
            AND entries.entryable_type = 'Transaction' AND entries.entryable_id = transactions.id
            AND jsonb_typeof(transactions.extra) = 'object'
            AND NOT (transactions.extra ? 'named_account')
          RETURNING transactions.id
        )
        UPDATE entries
        SET updated_at = clock_timestamp()
        FROM recorded
        WHERE entries.entryable_type = 'Transaction' AND entries.entryable_id = recorded.id
      SQL
    end
end
