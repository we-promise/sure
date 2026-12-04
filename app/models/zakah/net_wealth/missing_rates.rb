# Records sync couldn't convert into their account's currency for lack of a
# rate. Balance::SyncCache drops such an entry, so from its date on the
# account's rows read as if it never happened. Each kind of record is read in
# one query, by the lookup's own rule: a usable explicit rate on the record,
# or a stored rate at most LOOKBACK_DAYS old.
#
# Holding::PortfolioCache does the opposite with a price: one it can't convert
# keeps its number under the account's currency, so the calculated holding
# looks domestic. Trades and security prices in another currency are checked
# for investment-type accounts.
module Zakah::NetWealth::MissingRates
  LOOKBACK_DAYS = Zakah::Rates::LOOKBACK_DAYS

  # The earliest such record's date by account id, up to `through`.
  def self.since(accounts, through:)
    ids = accounts.map(&:id)
    return {} if ids.empty?

    investment_ids = accounts.select { |account| account.balance_type == :investment }.map(&:id)
    found = [ entries_since(ids, through) ]
    found += [ trades_since(investment_ids, through), prices_since(investment_ids, through) ] if investment_ids.any?
    found.reduce { |all, more| all.merge(more) { |_, date, other| [ date, other ].min } }
  end

  # Entries as Balance::SyncCache#entries_scope selects them, in another
  # currency. Money#exchange_to uses an explicit rate in place of a lookup,
  # so one that is set but isn't a positive number drops the entry as well.
  def self.entries_since(ids, through)
    explicit_rate = "COALESCE(transactions.extra, trades.extra) ->> 'exchange_rate'"
    Entry.joins(:account)
      .joins("LEFT JOIN transactions ON entries.entryable_type = 'Transaction' AND transactions.id = entries.entryable_id")
      .joins("LEFT JOIN trades ON entries.entryable_type = 'Trade' AND trades.id = entries.entryable_id")
      .where(account_id: ids, date: ..through)
      .excluding_pending.excluding_split_parents
      .where("UPPER(entries.currency) <> UPPER(accounts.currency)")
      .where(no_usable_rate(explicit_rate, "entries.currency", "entries.date"))
      .group(:account_id).minimum(:date)
  end

  # Trades whose price is in another currency. PortfolioCache converts a
  # trade's price without the trade's explicit rate, so only a stored rate
  # helps. A trade with no units sets no price.
  def self.trades_since(ids, through)
    Entry.joins(:account)
      .joins("INNER JOIN trades ON entries.entryable_type = 'Trade' AND trades.id = entries.entryable_id")
      .where(account_id: ids, date: ..through)
      .where("trades.qty <> 0 AND UPPER(trades.currency) <> UPPER(accounts.currency)")
      .where(no_stored_rate("trades.currency", "entries.date"))
      .group(:account_id).minimum(:date)
  end

  # Security prices in another currency, for a security the account trades
  # or holds, from its first balance row on: an older price can't reach a row.
  def self.prices_since(ids, through)
    held = Security::Price.sanitize_sql_array([ <<~SQL.squish, { ids: ids } ])
      SELECT entries.account_id, trades.security_id FROM entries
        INNER JOIN trades ON entries.entryable_type = 'Trade' AND trades.id = entries.entryable_id
        WHERE entries.account_id IN (:ids)
      UNION
      SELECT holdings.account_id, holdings.security_id FROM holdings WHERE holdings.account_id IN (:ids)
    SQL

    Security::Price.joins("INNER JOIN (#{held}) held ON held.security_id = security_prices.security_id")
      .joins("INNER JOIN accounts ON accounts.id = held.account_id")
      .where(date: ..through)
      .where("security_prices.date >= (SELECT MIN(balances.date) FROM balances WHERE balances.account_id = held.account_id)")
      .where("UPPER(security_prices.currency) <> UPPER(accounts.currency)")
      .where(no_stored_rate("security_prices.currency", "security_prices.date"))
      .group("held.account_id").minimum(:date)
  end

  # SQL: the text is a plain decimal above zero. Regex only: a cast inside
  # CASE can still raise when Postgres folds a constant.
  def self.positive_number(text)
    "COALESCE((#{text}) ~ '^ *[0-9]*\\.?[0-9]+ *$' AND (#{text}) !~ '^ *0*\\.?0* *$', FALSE)"
  end

  # SQL: the explicit rate isn't a positive number, and it is set, so it is
  # used and fails, or it is blank and no stored rate is found either.
  def self.no_usable_rate(explicit_rate, currency, date)
    "NOT #{positive_number(explicit_rate)} AND " \
      "(NULLIF(BTRIM(#{explicit_rate}), '') IS NOT NULL OR #{no_stored_rate(currency, date)})"
  end

  # SQL: no rate is stored from the record's currency into its account's on
  # its date or up to LOOKBACK_DAYS before.
  def self.no_stored_rate(currency, date)
    <<~SQL.squish
      NOT EXISTS (
        SELECT 1 FROM exchange_rates
        WHERE exchange_rates.from_currency = UPPER(#{currency})
          AND exchange_rates.to_currency = UPPER(accounts.currency)
          AND exchange_rates.rate > 0
          AND exchange_rates.date BETWEEN #{date} - #{LOOKBACK_DAYS} AND #{date}
      )
    SQL
  end
  private_class_method :entries_since, :trades_since, :prices_since, :no_usable_rate, :positive_number, :no_stored_rate
end
