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
    treatments = ZakatReview::ASSET_TREATMENTS.fetch(account.accountable_type, []).map do |kind|
      [ zakat_treatment(kind, investment: account.investment?), kind ]
    end
    [ [ t("zakat.skip"), "" ], *treatments, [ t("zakat.unsure"), "unknown" ] ]
  end

  def zakat_treatment(kind, investment: false)
    return t("zakat.brokerage_cash") if investment && kind == "cash"
    return t("zakat.sections.#{kind}") if ZakatReview::Calculation::SECTIONS.include?(kind)

    t("zakat.coverage.purposes.#{kind}")
  end

  def zakat_options(keys, namespace)
    keys.map { |key| [ t("zakat.coverage.#{namespace}.#{key}"), key ] }
  end
end
