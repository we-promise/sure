class Holding::CurrentForInvestmentAccounts
  # Picks the current rows by id, in two halves that never read the same
  # account. Written as `id IN` over both, not as an OR of two conditions: an
  # OR makes Postgres check every row the accounts ever had.
  #
  # Accounts without provider holdings keep a row per security per day, so the
  # recursive part steps through the (account_id, security_id, date, currency)
  # index from one security to the next, and then takes each security's latest
  # row in the account's currency. Its cost follows the number of securities,
  # not the length of the history.
  #
  # Accounts with provider holdings take the rows of their latest import day,
  # computed once per account: as a subquery correlated to every row it would
  # be quadratic in the provider rows an account keeps. The list of these
  # accounts to leave out of the first half names each once: with a row per
  # provider holding it outgrows work_mem, and Postgres then reads the whole
  # list again for every row it checks.
  CURRENT_HOLDINGS_SQL = <<~SQL.squish.freeze
    holdings.id IN (
      WITH RECURSIVE positions(account_id, currency, security_id) AS (
        SELECT accounts.id, accounts.currency, (
          SELECT first_holdings.security_id
          FROM holdings first_holdings
          WHERE first_holdings.account_id = accounts.id
          ORDER BY first_holdings.security_id
          LIMIT 1
        )
        FROM accounts
        WHERE accounts.id IN (:account_ids)
          AND accounts.id NOT IN (
            SELECT DISTINCT provider_holdings.account_id
            FROM holdings provider_holdings
            WHERE provider_holdings.account_id IN (:account_ids)
              AND provider_holdings.account_provider_id IS NOT NULL
          )
        UNION ALL
        SELECT positions.account_id, positions.currency, (
          SELECT next_holdings.security_id
          FROM holdings next_holdings
          WHERE next_holdings.account_id = positions.account_id
            AND next_holdings.security_id > positions.security_id
          ORDER BY next_holdings.security_id
          LIMIT 1
        )
        FROM positions
        WHERE positions.security_id IS NOT NULL
      )
      SELECT (
        SELECT latest_holdings.id
        FROM holdings latest_holdings
        WHERE latest_holdings.account_id = positions.account_id
          AND latest_holdings.security_id = positions.security_id
          AND latest_holdings.currency = positions.currency
        ORDER BY latest_holdings.date DESC
        LIMIT 1
      )
      FROM positions
      WHERE positions.security_id IS NOT NULL
      UNION ALL
      SELECT imported_holdings.id
      FROM holdings imported_holdings
      INNER JOIN (
        SELECT provider_holdings.account_id, MAX(provider_holdings.updated_at::date) AS import_day
        FROM holdings provider_holdings
        WHERE provider_holdings.account_id IN (:account_ids)
          AND provider_holdings.account_provider_id IS NOT NULL
        GROUP BY provider_holdings.account_id
      ) latest_imports ON latest_imports.account_id = imported_holdings.account_id
        AND latest_imports.import_day = imported_holdings.updated_at::date
      WHERE imported_holdings.account_provider_id IS NOT NULL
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
