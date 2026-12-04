# Records sync couldn't convert into their account's currency for lack of a
# rate. Balance::SyncCache drops such an entry, so from its date on the
# account's rows read as if it never happened. Each kind of record is read in
# one query, by the lookup's own rule: a usable explicit rate on the record,
# or a stored rate at most LOOKBACK_DAYS old.
module Zakah::NetWealth::MissingRates
  LOOKBACK_DAYS = Zakah::Rates::LOOKBACK_DAYS

  # The earliest such record's date by account id, up to `through`.
  def self.since(accounts, through:)
    ids = accounts.map(&:id)
    return {} if ids.empty?

    entries_since(ids, through)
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
      .where("NOT #{positive_number(explicit_rate)} AND " \
             "(NULLIF(BTRIM(#{explicit_rate}), '') IS NOT NULL OR #{no_stored_rate("entries.currency", "entries.date")})")
      .group(:account_id).minimum(:date)
  end

  # SQL: the text is a plain decimal above zero. Regex only: a cast inside
  # CASE can still raise when Postgres folds a constant.
  def self.positive_number(text)
    "COALESCE((#{text}) ~ '^ *[0-9]*\\.?[0-9]+ *$' AND (#{text}) !~ '^ *0*\\.?0* *$', FALSE)"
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
  private_class_method :entries_since, :positive_number, :no_stored_rate
end
