class Transaction::Grouper
  Group = Data.define(:grouping_key, :display_name, :entries, :merchant, :transaction_type)

  # Returns the active grouping strategy class.
  # Change this method to swap algorithms without touching the wizard.
  def self.strategy
    Transaction::Grouper::ByMerchantOrName
  end

  # The entries' amounts, ignoring sign, added up in `currency` at the same rates as the
  # transaction list's totals (ExchangeRate.rate_sql). nil when a currency has no stored
  # rate at all: a partial sum would read as the whole group's.
  def self.total_in(entries, currency:)
    currency = Money::Currency.new(currency).iso_code
    rate = ExchangeRate.rate_sql(from: "UPPER(entries.currency)", to: ":currency", on: "entries.date")
    totals = Entry.sanitize_sql_array([
      "COALESCE(SUM(ABS(entries.amount * #{rate})), 0), COUNT(*) FILTER (WHERE (#{rate}) IS NULL)",
      { currency: currency }
    ])
    total, unconverted = Entry.where(id: entries.map(&:id)).pick(Arel.sql(totals))

    Money.new(total, currency) if unconverted.zero?
  end

  # @param entries [ActiveRecord::Relation] pre-scoped entries to group (caller controls authorization)
  # @param limit [Integer] max number of groups to return
  # @param offset [Integer] number of groups to skip (for pagination)
  # @return [Array<Group>]
  def self.call(entries, limit: 20, offset: 0)
    raise NotImplementedError, "#{name} must implement .call"
  end
end
