module Zakat
  # status: :due | :not_due | :disabled | :missing_settings | :missing_prices
  Result = Data.define(
    :status, :reason, :madhhab, :lines,
    :net, :nisab, :zakat_due, :already_paid, :remaining,
    :start_date, :zakat_date,
    :nisab_detail,  # { basis:, gold_per_gram:, silver_per_gram:, source: }
    :hawl_detail    # { net_at_start:, nisab_at_start:, net_at_end:, nisab_at_end:, reached_zero_on: }
  )
end
