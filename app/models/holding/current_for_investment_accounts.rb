class Holding::CurrentForInvestmentAccounts
  # The same rows as Account#current_holdings, for many accounts at once: a
  # linked account's provider rows on its latest provider snapshot date,
  # leaving out closed provider links, otherwise each security's latest row in
  # the account currency.
  #
  # The snapshot is keyed on the holding's date, not on updated_at::date. That
  # is a UTC day, which two local days' syncs can share, and a row a later sync
  # imports unchanged keeps its old one.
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
      AND (holdings.account_id, holdings.account_provider_id) NOT IN (
        SELECT closed_links.account_id, closed_links.id
        FROM account_providers closed_links
        WHERE closed_links.id IN (:closed_provider_ids)
      )
      AND (holdings.account_id, holdings.date) IN (
        SELECT provider_holdings.account_id, MAX(provider_holdings.date)
        FROM holdings provider_holdings
        WHERE provider_holdings.account_id IN (:account_ids)
          AND provider_holdings.account_provider_id IS NOT NULL
          AND (provider_holdings.account_id, provider_holdings.account_provider_id) NOT IN (
            SELECT closed_links.account_id, closed_links.id
            FROM account_providers closed_links
            WHERE closed_links.id IN (:closed_provider_ids)
          )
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

    # A closed link hides rows only on the account it is linked to, as in
    # Account#current_holdings. Relinking can leave its rows on another account.
    def closed_provider_ids
      AccountProvider.where(account_id: account_ids).closed_holdings_ids
    end
end
