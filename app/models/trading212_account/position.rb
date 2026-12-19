# The raw ticker identifies a Trading 212 position even when instrument
# metadata changes the security we resolve it to. Only the date varies
# between its daily external ids.
module Trading212Account::Position
  PREFIX = "trading212_position_"
  DATE_SUFFIX = "_YYYY-MM-DD"

  def self.external_id(account_id, ticker, date)
    "#{PREFIX}#{account_id}_#{ticker}_#{date}"
  end

  def self.history(holdings, external_id:, account_provider_id:, currency:)
    return unless account_provider_id && external_id&.start_with?(PREFIX)

    position_id = external_id[...-DATE_SUFFIX.length]
    holdings.where(account_provider_id: account_provider_id, currency: currency)
      .where("holdings.external_id = ? || to_char(holdings.date, ?)", position_id, DATE_SUFFIX)
  end

  # Trades move to the latest resolved security. Replay the original lock
  # there, on the day it was set, without rewriting historical snapshots.
  ANCHOR_SECURITY_ID = <<~SQL.squish.freeze
    CASE WHEN starts_with(holdings.external_id, '#{PREFIX}') THEN (
      SELECT snapshot.security_id FROM holdings snapshot
      WHERE snapshot.account_id = holdings.account_id
        AND snapshot.account_provider_id = holdings.account_provider_id
        AND snapshot.currency = holdings.currency
        AND snapshot.external_id = left(holdings.external_id, -#{DATE_SUFFIX.length}) || to_char(snapshot.date, '#{DATE_SUFFIX}')
        AND snapshot.date >= holdings.date
      ORDER BY snapshot.date DESC LIMIT 1
    ) END
  SQL
end
