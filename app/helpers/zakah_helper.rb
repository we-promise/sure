module ZakahHelper
  # A Gregorian date in the family's date format, with its Hijri date when known.
  def zakah_date(date, hijri)
    gregorian = format_date(date)
    return gregorian if hijri.nil?

    t("zakah.dates.both", gregorian: gregorian, hijri: zakah_hijri_date(hijri))
  end

  # While price history downloads, one "preparing" notice stands in for the
  # missing-price gaps it will fill.
  def zakah_gaps_to_show(gaps, preparing_prices:)
    preparing_prices ? gaps.reject { |gap| gap.reason == :missing_metal_quote } : gaps
  end

  def zakah_hijri_date(hijri)
    t("zakah.dates.hijri", day: hijri.day, month: t("zakah.dates.hijri_months").fetch(hijri.month - 1), year: hijri.year)
  end
end
