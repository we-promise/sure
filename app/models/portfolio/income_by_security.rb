# Income by the security that paid it. A dividend names a security only when
# the provider recorded one, so whatever cannot be named is kept as
# `unattributed` (total - attributed) and the table adds up to `total`.
# Built from plain values (Portfolio::Income#to_h's `by_security`, `total`,
# `events` and `reinvested_by_security`), so it survives a cached
# Portfolio::Performance#income.
class Portfolio::IncomeBySecurity
  # `kind` is :security, :cash, :unattributed or :total; only the first names a
  # security.
  Row = Data.define(:kind, :security, :amount, :events, :reinvested)
  # One income entry, "Dividend" or "Interest" by its label. A reversal is a
  # negative amount.
  Event = Data.define(:entry_id, :account_id, :date, :label, :amount)

  attr_reader :amounts, :total, :reinvested_amounts

  # Keyed by the id as Security's uuid type casts it, as the row lookup reads it
  # back, so two spellings of one id are summed. An id that is not a uuid has
  # no key and stays in #unattributed.
  # Built from a Portfolio::Income#to_h hash, cached or not, with .from_income.
  # Events and reinvested are required, so a caller cannot drop them and report
  # every dividend as cash received.
  def initialize(amounts:, total:, events:, reinvested:)
    @amounts = canonical_sums(amounts)
    @total = total
    @events = Array(events).map { |event| event.to_h.with_indifferent_access }
    @reinvested_amounts = canonical_sums(reinvested)
  end

  def self.from_income(income)
    income = income.to_h.with_indifferent_access
    new(amounts: income[:by_security], total: income[:total], events: income[:events], reinvested: income[:reinvested_by_security])
  end

  def self.canonical_id(id)
    Security.type_for_attribute(:id).cast(id.to_s)
  end

  # Largest first, then by ticker and id for a stable order. An id with no
  # Security is not a row; it is part of #unattributed.
  def rows
    @rows ||= securities.filter_map { |security|
      Row.new(
        kind: :security, security: security, amount: amounts.fetch(security.id.to_s),
        events: events_by_security.fetch(security.id.to_s, []),
        reinvested: reinvested_amounts.fetch(security.id.to_s, BigDecimal(0))
      )
    }.sort_by { |row| [ -row.amount, row.security.ticker.to_s, row.security.id.to_s ] }
  end

  # The securities, then the accounts' own cash as one row, whose tickers
  # (Security.cash_for) mean nothing to a reader, then the income tied to no
  # security, each when there is any, then the total they add up to.
  def table_rows
    cash, paying = rows.partition { |row| row.security.cash? }
    cash_row = Row.new(kind: :cash, security: nil, amount: cash.sum(BigDecimal(0), &:amount), events: in_order(cash.flat_map(&:events)), reinvested: BigDecimal(0))
    unattributed_row = Row.new(kind: :unattributed, security: nil, amount: unattributed, events: unattributed_events, reinvested: BigDecimal(0))
    total_row = Row.new(kind: :total, security: nil, amount: total, events: [], reinvested: reinvested)

    [ *paying, (cash_row if cash.any?), (unattributed_row if unattributed_events.any? || !unattributed.zero?), total_row ].compact
  end

  # Takes a Security or its id; zero when nothing is attributed to it. A
  # Security is read by its id: its to_s is not the id.
  def amount_for(security_or_id)
    id = security_or_id.respond_to?(:id) ? security_or_id.id : security_or_id
    amounts.fetch(self.class.canonical_id(id), BigDecimal(0))
  end

  # What the security paid into these accounts.
  def amount_from(security, account_ids)
    events_by_security.fetch(security.id.to_s, []).sum(BigDecimal(0)) { |event| account_ids.include?(event.account_id) ? event.amount : 0 }
  end

  def attributed
    @attributed ||= rows.sum(BigDecimal(0), &:amount)
  end

  # Income with no security recorded, or one this install does not have.
  def unattributed
    @unattributed ||= total - attributed
  end

  # Whether anything was paid, counting payments a reversal cancelled out.
  def payments?
    events_by_security.any?
  end

  def any?
    rows.any? || !unattributed.zero?
  end

  # The events no row claims: no security recorded, or one this install does
  # not have. They sum to #unattributed.
  def unattributed_events
    @unattributed_events ||= begin
      named = rows.map { |row| row.security.id.to_s }
      in_order(events_by_security.reject { |id, _| named.include?(id) }.values.flatten)
    end
  end

  # Securities whose net income in the period is positive. The unattributed
  # group is not a payer, and nor is an account's own cash (Security.cash_for).
  def payers
    rows.count { |row| row.amount.positive? && !row.security.cash? }
  end

  # Income that was reinvested, and so not received as cash. Includes a
  # security this install does not have: its income is in #unattributed, and
  # it was reinvested all the same.
  def reinvested
    reinvested_amounts.values.sum(BigDecimal(0))
  end

  def cash_received
    total - reinvested
  end

  private
    def in_order(events)
      events.sort_by { |event| [ event.date, event.entry_id.to_s ] }
    end

    def canonical_sums(amounts)
      (amounts || {}).each_with_object({}) do |(id, amount), keyed|
        key = self.class.canonical_id(id)
        keyed[key] = keyed.fetch(key, BigDecimal(0)) + amount if key
      end
    end

    # { canonical id or nil => [Event] }, in the order given: oldest first,
    # as Portfolio::Income#events lists them. An event of nothing is left out:
    # a stock dividend pays units, and its entry carries no cash.
    def events_by_security
      @events_by_security ||= @events
        .map { |event| [ event[:security_id] && self.class.canonical_id(event[:security_id]), build_event(event) ] }
        .reject { |_id, event| event.amount.zero? }
        .group_by(&:first)
        .transform_values { |pairs| pairs.map(&:last) }
    end

    def build_event(event)
      date = event[:date].is_a?(Date) ? event[:date] : Date.iso8601(event[:date].to_s)
      Event.new(entry_id: event[:entry_id], account_id: event[:account_id], date: date, label: event[:label], amount: BigDecimal(event[:amount].to_s))
    end

    def securities
      return [] if amounts.empty?

      # Securities are global and the ids come from this family's own
      # entries; a per-family securities table would need a scope here.
      Security.where(id: amounts.keys).to_a
    end
end
