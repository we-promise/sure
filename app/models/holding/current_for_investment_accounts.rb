class Holding::CurrentForInvestmentAccounts
  # The same rows as Account#current_holdings, for many accounts at once: a
  # linked account's provider rows on its latest provider snapshot date,
  # leaving out closed provider links, otherwise each security's latest row in
  # the account currency.
  #
  # The snapshot is keyed on the holding's date, not on updated_at. Syncs date
  # rows in the family's time zone while updated_at::date is the UTC day, and a
  # row a later sync imports unchanged keeps its old updated_at.
  #
  # Each requested account's latest provider snapshot date is computed once,
  # grouped by account, rather than as a subquery correlated to every row.
  # Correlated, it rescans the account's provider holdings per row, which is
  # quadratic in the number of provider rows an account keeps. The grouped
  # subquery is limited to the requested accounts so its cost follows them,
  # not the whole table. Accounts without provider holdings likewise take each
  # security's latest row in one DISTINCT ON pass, not one lookup per row.
  CURRENT_HOLDINGS_SQL = <<~SQL.squish.freeze
    (
      holdings.account_provider_id IS NOT NULL
      AND holdings.account_provider_id <> ALL (CAST(:closed_provider_ids AS uuid[]))
      AND (holdings.account_id, holdings.date) IN (
        SELECT provider_holdings.account_id, MAX(provider_holdings.date)
        FROM holdings provider_holdings
        WHERE provider_holdings.account_id IN (:account_ids)
          AND provider_holdings.account_provider_id IS NOT NULL
          AND provider_holdings.account_provider_id <> ALL (CAST(:closed_provider_ids AS uuid[]))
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
      .where(CURRENT_HOLDINGS_SQL, account_ids: account_ids, closed_provider_ids: closed_provider_ids)
  end

  private
    attr_reader :account_ids

    # As a Postgres array literal, so an empty list excludes nothing. A bound
    # empty Ruby array becomes NULL, which would exclude every row.
    def closed_provider_ids
      "{#{AccountProvider.where(account_id: account_ids).closed_holdings_ids.join(",")}}"
    end
end
