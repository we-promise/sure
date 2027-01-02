class Holding::CurrentForInvestmentAccounts
  # Each requested account's latest provider import day is computed once,
  # grouped by account, rather than as a subquery correlated to every row.
  # Correlated, it rescans the account's provider holdings per row, which is
  # quadratic in the number of provider rows an account keeps. The grouped
  # subquery is limited to the requested accounts so its cost follows them,
  # not the whole table. Accounts without provider holdings likewise take each
  # security's latest row in one DISTINCT ON pass, not one lookup per row.
  # A cash-anchored account carries holdings in their own currency, and carries
  # a provider snapshot forward as a calculated row (see Account#current_holdings),
  # so it takes each security's latest row up to today in any currency,
  # provider or not.
  # The list of accounts with provider holdings names each once, so Postgres can
  # hash it without rereading a row per holding when it outgrows work_mem.
  ANCHORED_ACCOUNT_IDS_SQL = <<~SQL.squish.freeze
    SELECT anchor_entries.account_id
    FROM entries anchor_entries
    INNER JOIN valuations anchors ON anchors.id = anchor_entries.entryable_id
    WHERE anchor_entries.account_id IN (:account_ids)
      AND anchor_entries.entryable_type = 'Valuation'
      AND anchors.kind = 'cash_anchor'
  SQL

  CURRENT_HOLDINGS_SQL = <<~SQL.squish.freeze
    (
      holdings.account_provider_id IS NOT NULL
      AND holdings.account_id NOT IN (#{ANCHORED_ACCOUNT_IDS_SQL})
      AND (holdings.account_id, holdings.updated_at::date) IN (
        SELECT provider_holdings.account_id, MAX(provider_holdings.updated_at::date)
        FROM holdings provider_holdings
        WHERE provider_holdings.account_id IN (:account_ids)
          AND provider_holdings.account_provider_id IS NOT NULL
        GROUP BY provider_holdings.account_id
      )
    ) OR holdings.id IN (
      SELECT DISTINCT ON (holdings.account_id, holdings.security_id) holdings.id
      FROM holdings
      INNER JOIN accounts ON accounts.id = holdings.account_id
      WHERE holdings.account_id IN (:account_ids)
        AND accounts.id IN (:account_ids)
        AND holdings.date <= :today
        AND NOT holdings.superseded
        AND (
          holdings.account_id IN (#{ANCHORED_ACCOUNT_IDS_SQL})
          OR (
            holdings.currency = accounts.currency
            AND holdings.account_id NOT IN (
              SELECT DISTINCT provider_holdings.account_id
              FROM holdings provider_holdings
              WHERE provider_holdings.account_id IN (:account_ids)
                AND provider_holdings.account_provider_id IS NOT NULL
            )
          )
        )
      ORDER BY holdings.account_id, holdings.security_id, holdings.date DESC,
        #{Holding::POSITION_ORDER}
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
      .where(CURRENT_HOLDINGS_SQL, account_ids: account_ids, today: Date.current)
  end

  private
    attr_reader :account_ids
end
