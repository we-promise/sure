# A transfer leg released before Transfer#release_transactions recorded the
# account on the other side keeps a name such as "Transfer to Savings" with
# nothing to tell Transaction#name_for which account that is, so it showed the
# account's name to members who cannot open it. The same goes for a recurring
# series made from such a name, or from a transfer fee's: its own name, the
# name it was detected with (kept when it was renamed) and each bank text it
# learned. A leg's account is recorded with the leg's name, as it applies only
# while the leg keeps that name.
#
# The released transfer row is gone, so the account is found by the name
# itself: where what follows the generated prefix is exactly the name of
# another account in the family, and of only one, that account is recorded.
# A deleted account, or one renamed since, cannot be told apart this way and
# is left alone. A name that matches an account by chance ("Transfer to Mum"
# beside an account called "Mum") names that account all the same.
class BackfillNamedAccountOnReleasedTransferLegs < ActiveRecord::Migration[8.1]
  GENERATED_NAME = "^(?:Transfer fee — )?(?:Transfer|Payment) (?:to|from) (.+)$"
  # Transaction::TRANSFER_KINDS as of this migration.
  TRANSFER_KINDS = %w[funds_movement cc_payment loan_payment investment_contribution].freeze

  def up
    execute <<~SQL.squish
      WITH named AS (
        SELECT transactions.id, MIN(other.id::text)::uuid AS account_id, MIN(other.name) AS account_name, MIN(entries.name) AS name
        FROM transactions
        JOIN entries ON entries.entryable_type = 'Transaction' AND entries.entryable_id = transactions.id
        JOIN accounts own ON own.id = entries.account_id
        JOIN accounts other ON other.family_id = own.family_id AND other.id <> own.id
          AND other.name = (regexp_match(entries.name, #{generated_name}))[1]
        WHERE transactions.kind NOT IN (#{TRANSFER_KINDS.map { |kind| connection.quote(kind) }.join(", ")})
          AND transactions.transfer_id IS NULL
          AND NOT (transactions.extra ? 'named_account')
          AND NOT EXISTS (
            SELECT 1 FROM transfers
            WHERE transfers.inflow_transaction_id = transactions.id OR transfers.outflow_transaction_id = transactions.id
          )
        GROUP BY transactions.id
        HAVING COUNT(*) = 1
      ),
      recorded AS (
        UPDATE transactions
        SET extra = transactions.extra || jsonb_build_object(
              'named_account', jsonb_build_object('account_id', named.account_id, 'account_name', named.account_name, 'name', named.name)
            ),
            updated_at = clock_timestamp()
        FROM named
        WHERE transactions.id = named.id
        RETURNING transactions.id
      )
      UPDATE entries
      SET updated_at = clock_timestamp()
      FROM recorded
      WHERE entries.entryable_type = 'Transaction' AND entries.entryable_id = recorded.id
    SQL

    # The series' own account, from its name or else the name it was detected
    # with; two names naming different accounts are ambiguous.
    execute <<~SQL.squish
      WITH named AS (
        SELECT recurring_transactions.id, MIN(other.id::text)::uuid AS account_id, MIN(other.name) AS account_name
        FROM recurring_transactions
        JOIN accounts other ON other.family_id = recurring_transactions.family_id
          AND other.id IS DISTINCT FROM recurring_transactions.account_id
          AND other.name IN (
            (regexp_match(recurring_transactions.name, #{generated_name}))[1],
            (regexp_match(recurring_transactions.matcher_hints ->> 'detected_name', #{generated_name}))[1]
          )
        WHERE recurring_transactions.destination_account_id IS NULL
          AND recurring_transactions.named_account = '{}'::jsonb
        GROUP BY recurring_transactions.id
        HAVING COUNT(*) = 1
      )
      UPDATE recurring_transactions
      SET named_account = jsonb_build_object('account_id', named.account_id, 'account_name', named.account_name),
          updated_at = clock_timestamp()
      FROM named
      WHERE recurring_transactions.id = named.id
    SQL

    # Each learned bank text's own account (RecurringTransaction#alias_named_account).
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
