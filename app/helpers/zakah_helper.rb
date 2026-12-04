# Presentation for the Zakah page and its forms.
module ZakahHelper
  # A gap's reason as a sentence, naming the account and date it is about.
  def zakah_gap_message(gap)
    account = gap.subject if gap.subject.is_a?(Account)
    t("zakah.gaps.#{gap.reason}", account: account&.name, date: gap.on && l(gap.on, format: :long))
  end

  def zakah_amount(money) = money ? format_money(money) : t("zakah.unknown_amount")

  def zakah_treatment_label(treatment) = t("zakah.treatments.#{treatment || :unknown}")

  # The fatwas behind a line's ruling. A debt has none of its own: the debts
  # step cites the madhab's debt ruling.
  def zakah_line_sources(line, rules) = line.ruling_key ? rules.assets.fetch(line.ruling_key).sources : []
end
