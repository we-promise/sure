module SplitsHelper
  # The decimals the entries table stores an amount with (amount, scale 4).
  # A split row never takes more, so the rows still add up to the total.
  SPLIT_AMOUNT_MAX_PRECISION = 4

  # A split row's amount for its money field: the value, the decimals to show
  # it with and the matching step. A saved amount keeps its decimals (an old
  # JPY 40.4 is not shown as 40), raised to min_precision (the total's), and
  # capped at what the entries table stores; a blank template row gets its
  # currency's.
  def split_amount_field(amount, currency:, min_precision: nil)
    value, precision = money_field_value(amount, currency: currency, min_precision: min_precision)
    precision = [ precision, SPLIT_AMOUNT_MAX_PRECISION ].min
    [ value, precision, split_amount_step(precision) ]
  end

  # The decimals of the amount being split, capped the same way, which every
  # row takes at least, so an imported JPY 80.4 can be split into amounts
  # that add up to it.
  def split_total_precision(entry)
    [ money_field_value(entry.amount, currency: entry.currency).last, SPLIT_AMOUNT_MAX_PRECISION ].min
  end

  private
    def split_amount_step(precision)
      precision.zero? ? "1" : "0.#{"0" * (precision - 1)}1"
    end
end
