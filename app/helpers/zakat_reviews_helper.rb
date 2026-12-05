module ZakatReviewsHelper
  def zakat_money(amount, currency)
    format_money(Money.new(BigDecimal(amount.to_s), currency),
      unit: currency, format: "%n %u", significant: false, strip_insignificant_zeros: true)
  end

  def zakat_comparison_rows(report)
    saved = report.review.snapshot
    current = report.cash_summary
    %w[cash mature_cash].map do |key|
      { key: key, before: saved.dig("cash_summary", key), after: current[key] }
    end + [ { key: "estimate", before: saved["total"], after: (report.calculation.total if report.complete?) } ]
  end

  def zakat_breakdown_rows(report)
    included = report.rows.pluck(:kind)
    report.calculation.due.select do |section, _|
      included.include?(section) || report.calculation.amounts.fetch(section).first.positive?
    end
  end

  def zakat_kinds(account)
    treatments = ZakatReview::ACCOUNT_TREATMENTS.fetch(account.accountable_type).map do |kind|
      label = account.investment? ? "zakat.brokerage_cash" : "zakat.sections.#{kind}"
      [ t(label), kind ]
    end
    [ [ t("zakat.skip"), "" ], *treatments, [ t("zakat.unsure"), "unknown" ] ]
  end
end
