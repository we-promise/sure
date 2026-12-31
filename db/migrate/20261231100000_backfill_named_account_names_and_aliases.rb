# Completes what BackfillNamedAccountOnReleasedTransferLegs recorded, for the
# names it left out:
#
# * A transaction's recorded account now applies while the transaction keeps
#   the name it was recorded with (Transaction::RECORDED_NAME_STILL_CURRENT_SQL);
#   one recorded without that name is given the transaction's current one.
# * A series keeps the account of the name it was detected with, which it
#   keeps in matcher_hints["detected_name"] when it is renamed.
# * Each bank text a series learned keeps its own account
#   (RecurringTransaction#alias_named_account).
#
# As before, a series' or alias's account is found by the name itself, and
# only where what follows the generated prefix is exactly the name of one
# other account in the family. Who could open an account deleted before this
# ran is not known, so such names stay hidden from everyone.
class BackfillNamedAccountNamesAndAliases < ActiveRecord::Migration[8.1]
  GENERATED_NAME = "^(?:Transfer fee — )?(?:Transfer|Payment) (?:to|from) (.+)$"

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

    execute <<~SQL.squish
      WITH named AS (
        SELECT recurring_transactions.id, MIN(other.id::text)::uuid AS account_id, MIN(other.name) AS account_name
        FROM recurring_transactions
        JOIN accounts other ON other.family_id = recurring_transactions.family_id
          AND other.id IS DISTINCT FROM recurring_transactions.account_id
          AND other.name = (regexp_match(recurring_transactions.matcher_hints ->> 'detected_name', #{generated_name}))[1]
        WHERE recurring_transactions.destination_account_id IS NULL
          AND recurring_transactions.named_account = '{}'::jsonb
          AND jsonb_typeof(recurring_transactions.matcher_hints) = 'object'
        GROUP BY recurring_transactions.id
        HAVING COUNT(*) = 1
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
          AND other.name = (regexp_match(alias.name, #{generated_name}))[1]
        WHERE recurring_transactions.destination_account_id IS NULL
          AND jsonb_typeof(recurring_transactions.matcher_hints) = 'object'
          AND NOT (recurring_transactions.matcher_hints ? 'alias_named_accounts')
        GROUP BY recurring_transactions.id, alias.name
        HAVING COUNT(*) = 1
      ),
      by_series AS (
        SELECT id, jsonb_object_agg(alias_name, jsonb_build_object('account_id', account_id, 'account_name', account_name)) AS accounts
        FROM named
        GROUP BY id
      )
      UPDATE recurring_transactions
      SET matcher_hints = recurring_transactions.matcher_hints || jsonb_build_object('alias_named_accounts', by_series.accounts),
          updated_at = clock_timestamp()
      FROM by_series
      WHERE recurring_transactions.id = by_series.id
    SQL
  end

  # The recorded accounts only keep names from being shown; nothing to undo.
  def down
  end

  private
    def generated_name
      connection.quote(GENERATED_NAME)
    end
end
