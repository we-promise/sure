# frozen_string_literal: true

# A card's bills as Pluggy's GET /bills lists them (PluggyAccount#raw_bills_payload).
class PluggyAccount::Bills
  include PluggyAccount::DataHelpers

  # A bill's rows run from about a day before the previous bill's closing to
  # a day or two before its own, and consecutive bills share a day or two.
  CLOSING_SLACK = 3.days

  def initialize(payload)
    @bills = Array(payload).filter_map { |bill| bill.with_indifferent_access if bill.is_a?(Hash) && bill["id"].present? }
      .select { |bill| parse_date(bill[:dueDate]) }
      .sort_by { |bill| parse_date(bill[:dueDate]) }
  end

  # The span of dates of each bill (id) that has a closing date and follows
  # a bill with one: from the previous closing to its own, widened by
  # CLOSING_SLACK. Pluggy leaves billClosingDate empty on older bills; those
  # have no span here.
  def periods
    @bills.each_cons(2).each_with_object({}) do |(previous, bill), periods|
      opened = parse_date(previous[:billClosingDate])
      closed = parse_date(bill[:billClosingDate])
      next if opened.nil? || closed.nil? || closed <= opened

      periods[bill[:id].to_s] = (opened - CLOSING_SLACK.in_days)..(closed + CLOSING_SLACK.in_days)
    end
  end

  # The bills whose span (#periods) starts on or after `date`: a snapshot of
  # rows read from that date on holds every row of them.
  def covered_since(date)
    spans = periods
    @bills.select { |bill| (span = spans[bill[:id].to_s]) && span.begin >= date }
  end

  # The bill due last.
  def latest
    @bills.last
  end
end
