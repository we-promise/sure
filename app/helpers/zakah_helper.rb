# Presentation for the Zakah page and its forms.
module ZakahHelper
  # A gap's reason as a sentence, naming its subject and date when known.
  def zakah_gap_message(gap)
    account = gap.subject if gap.subject.is_a?(Account)
    metal = t("zakah.metals.#{gap.subject}") if gap.reason == :missing_metal_quote
    t("zakah.gaps.#{gap.reason}", account: account&.name, metal: metal, date: gap.on && l(gap.on, format: :long))
  end

  def zakah_amount(money) = money ? format_money(money) : t("zakah.unknown_amount")

  def zakah_treatment_label(treatment) = t("zakah.treatments.#{treatment || :unknown}")

  def zakah_asset_kind_options(account)
    Zakah::Classification.kind_choices(account).map { |kind| [ t("zakah.asset_kinds.#{kind}"), kind ] }
  end

  # How an account's type alone decides its ruling, where the form asks no kind.
  def zakah_type_ruling_label(account, rules)
    treatment = Zakah::Classification.treatment(account, nil, rules)
    zakah_treatment_label(treatment) if treatment
  end

  # The fatwas behind a line's ruling. A debt has none of its own: the debts
  # step cites the madhab's debt ruling.
  def zakah_line_sources(line, rules) = line.ruling_key ? rules.assets.fetch(line.ruling_key).sources : []

  def zakah_surplus_first?(rules) = rules.debts.value.fetch(:method) == :surplus_first

  def zakah_debt_offset_options
    ZakahAccountSetting::DEBT_OFFSETS.map { |offset| [ t("zakah.debt_offsets.#{offset}"), offset ] }
  end

  # A Gregorian date in the family's date format, with its Hijri date when known.
  def zakah_date(date, hijri)
    gregorian = format_date(date)
    return gregorian if hijri.nil?

    t("zakah.dates.both", gregorian: gregorian, hijri: zakah_hijri_date(hijri))
  end

  def zakah_hijri_date(hijri)
    t("zakah.dates.hijri", day: hijri.day, month: t("zakah.dates.hijri_months").fetch(hijri.month - 1), year: hijri.year)
  end

  # While price history downloads, one "preparing" notice stands in for the
  # missing-price gaps it will fill.
  def zakah_gaps_to_show(gaps, preparing_prices:)
    preparing_prices ? gaps.reject { |gap| gap.reason == :missing_metal_quote } : gaps
  end
end
