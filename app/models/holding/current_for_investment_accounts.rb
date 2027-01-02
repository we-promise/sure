class Holding::CurrentForInvestmentAccounts
  # A linked account holds what its newest provider snapshot says. The links
  # that carry the account's latest holding date (as Account#current_holdings
  # reads it) win, a link behind them is superseded however recently it
  # imported, and zero-quantity rows are only dropped afterwards, so a closure
  # is never mistaken for a position that was merely left out. A link whose
  # provider explicitly reported no holdings cannot win: the zero rows it wrote
  # would hide what the account's other links still hold.
  #
  # Within a winning link, the rows of the latest holding date are current, and
  # so are those of its latest import day, which keeps securities whose prices
  # are dated earlier than the import. The day alone would lose the rows a
  # later import or edit left unchanged. A link can import several dates in
  # one day, so each security and currency keeps only its latest row.
  #
  # Each requested account's winners are computed once, grouped by account,
  # rather than as a subquery correlated to every row. Correlated, it rescans
  # the account's provider holdings per row, which is quadratic in the number
  # of provider rows an account keeps. The grouped subqueries are limited to
  # the requested accounts so their cost follows them, not the whole table.
  # Accounts without provider holdings likewise take each security's latest
  # row in one DISTINCT ON pass, not one lookup per row.
  CURRENT_HOLDINGS_SQL = <<~SQL.squish.freeze
    holdings.id IN (
      SELECT DISTINCT ON (candidates.account_id, candidates.security_id, candidates.currency) candidates.id
      FROM holdings candidates
      WHERE candidates.account_id IN (:account_ids)
        AND candidates.account_provider_id IN (
          SELECT winning.account_provider_id
          FROM holdings winning
          WHERE winning.account_id IN (:account_ids)
            AND winning.account_provider_id IS NOT NULL
            AND winning.account_provider_id NOT IN (:links_without_holdings)
            AND (winning.account_id, winning.date) IN (
              SELECT dated_holdings.account_id, MAX(dated_holdings.date)
              FROM holdings dated_holdings
              WHERE dated_holdings.account_id IN (:account_ids)
                AND dated_holdings.account_provider_id IS NOT NULL
                AND dated_holdings.account_provider_id NOT IN (:links_without_holdings)
              GROUP BY dated_holdings.account_id
            )
        )
        AND (
          (candidates.account_provider_id, candidates.updated_at::date) IN (
            SELECT provider_holdings.account_provider_id, MAX(provider_holdings.updated_at::date)
            FROM holdings provider_holdings
            WHERE provider_holdings.account_id IN (:account_ids)
              AND provider_holdings.account_provider_id IS NOT NULL
            GROUP BY provider_holdings.account_provider_id
          )
          OR (candidates.account_provider_id, candidates.date) IN (
            SELECT latest_dates.account_provider_id, MAX(latest_dates.date)
            FROM holdings latest_dates
            WHERE latest_dates.account_id IN (:account_ids)
              AND latest_dates.account_provider_id IS NOT NULL
            GROUP BY latest_dates.account_provider_id
          )
        )
      ORDER BY candidates.account_id, candidates.security_id, candidates.currency, candidates.date DESC, candidates.updated_at DESC, candidates.id DESC
    )
    OR holdings.id IN (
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
      .where(CURRENT_HOLDINGS_SQL, account_ids: account_ids, links_without_holdings: links_without_holdings)
  end

  private
    attr_reader :account_ids

    def links_without_holdings
      AccountProvider.where(account_id: account_ids).reporting_no_holdings.select(:id)
    end
end
