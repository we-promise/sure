module ZakatReviewsHelper
  def zakat_money(amount, currency, **options)
    format_money(Money.new(BigDecimal(amount.to_s), currency), options)
  end

  def zakat_kinds(account)
    treatments = ZakatReview::ACCOUNT_TREATMENTS.fetch(account.accountable_type).map do |kind|
      label = account.investment? ? "zakat.brokerage_cash" : "zakat.sections.#{kind}"
      [ t(label), kind ]
    end
    [ [ t("zakat.skip"), "" ], *treatments, [ t("zakat.unsure"), "unknown" ] ]
  end
end
