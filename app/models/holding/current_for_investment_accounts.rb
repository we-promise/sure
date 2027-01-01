class Holding::CurrentForInvestmentAccounts
  # Each requested account's latest provider import day is computed once,
  # grouped by account, rather than as a subquery correlated to every row.
  # Correlated, it rescans the account's provider holdings per row, which is
  # quadratic in the number of provider rows an account keeps. The grouped
  # subquery is limited to the requested accounts so its cost follows them,
  # not the whole table. Accounts without provider holdings likewise take each
  # security's latest row in one DISTINCT ON pass, not one lookup per row.
  #
  # A provider that closed every position it held is left out, rows and
  # import day both: closed by its rows (Holding::CLOSED_PROVIDER_IDS_SQL)
  # or, for a SimpleFIN link, by the closure its processor recorded
  # (holdings_closed_on). Its zero rows would otherwise make the day it
  # closed the account's latest import day and hide another provider's
  # positions imported earlier, and a link whose zero row a calculated row
  # kept out would still show what it held before. The column is read here
  # and not the payload, as AccountProvider.closed_by_payload does: the
  # payload is encrypted, so it would cost every page a query and its
  # decryption, and the processor sets the column when it applies one.
  CLOSED_PROVIDER_IDS_SQL = <<~SQL.squish.freeze
    #{Holding::CLOSED_PROVIDER_IDS_SQL}
    UNION ALL
    SELECT account_providers.id
    FROM account_providers
    INNER JOIN simplefin_accounts ON simplefin_accounts.id = account_providers.provider_id
    WHERE account_providers.account_id IN (:account_ids)
      AND account_providers.provider_type = 'SimplefinAccount'
      AND simplefin_accounts.holdings_closed_on IS NOT NULL
  SQL

  CURRENT_HOLDINGS_SQL = <<~SQL.squish.freeze
    (
      holdings.account_provider_id IS NOT NULL
      AND holdings.account_provider_id NOT IN (#{CLOSED_PROVIDER_IDS_SQL})
      AND (holdings.account_id, holdings.updated_at::date) IN (
        SELECT provider_holdings.account_id, MAX(provider_holdings.updated_at::date)
        FROM holdings provider_holdings
        WHERE provider_holdings.account_id IN (:account_ids)
          AND provider_holdings.account_provider_id IS NOT NULL
          AND provider_holdings.account_provider_id NOT IN (#{CLOSED_PROVIDER_IDS_SQL})
        GROUP BY provider_holdings.account_id
      )
    ) OR holdings.id IN (
      SELECT DISTINCT ON (latest_holdings.account_id, latest_holdings.security_id) latest_holdings.id
      FROM holdings latest_holdings
      INNER JOIN accounts ON accounts.id = latest_holdings.account_id
      WHERE latest_holdings.account_id IN (:account_ids)
        AND accounts.id IN (:account_ids)
        AND latest_holdings.currency = accounts.currency
        AND latest_holdings.account_id NOT IN (
          SELECT provider_holdings.account_id
          FROM holdings provider_holdings
          WHERE provider_holdings.account_id IN (:account_ids)
            AND provider_holdings.account_provider_id IS NOT NULL
        )
      ORDER BY latest_holdings.account_id, latest_holdings.security_id, latest_holdings.date DESC
    )
  SQL

  def initialize(account_ids)
    @account_ids = account_ids
  end

  def relation
    return Holding.none if account_ids.empty?

    Holding
      .where(account_id: account_ids)
      .where.not(qty: 0)
      .where(CURRENT_HOLDINGS_SQL, account_ids: account_ids)
  end

  private
    attr_reader :account_ids
end
