module ZakatReviewsHelper
  def zakat_money(amount, currency)
    format_money(Money.new(amount, currency))
  end

  def zakat_kinds(account)
    types = account.accountable_type == "Property" ? %w[home rental trade] : %w[cash rent]
    [ [ t("zakat.skip"), "" ] ] + types.map { |kind| [ t("zakat.sections.#{kind}"), kind ] } +
      [ [ t("zakat.unsure"), "unknown" ] ]
  end
end
