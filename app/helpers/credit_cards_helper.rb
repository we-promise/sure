module CreditCardsHelper
  def credit_card_day_of_month_options
    (1..31).map { |day| [ localized_ordinal(day), day ] }
  end

  def credit_card_day_count_convention_options
    CreditCard::DAY_COUNT_BASES.keys.map do |convention|
      [ t("credit_cards.form.day_count_convention_#{convention}", raise: true), convention ]
    end
  end

  # The Overview's interest figure, worded as what the open cycle costs if the
  # closed statement is not paid in full by its due date. A zero figure means
  # grace applies, so it is shown bare. Residual interest, left by an earlier
  # carried statement, accrues however this statement is paid.
  def credit_card_interest_if_unpaid(interest, due_date:, today:, residual: false)
    return t("credit_cards.tabs.overview.unknown") if interest.nil?

    amount = format_money(interest)
    return amount if interest.zero?
    return t("credit_cards.tabs.overview.interest_residual", amount: amount) if residual
    return t("credit_cards.tabs.overview.interest_if_not_paid", amount: amount) if due_date.nil?

    key = due_date < today ? "interest_not_paid_by" : "interest_if_not_paid_by"
    t("credit_cards.tabs.overview.#{key}", amount: amount, date: l(due_date, format: :short_with_year))
  end

  def credit_card_due_countdown(days)
    return nil if days.nil?
    return t("credit_cards.due.overdue", count: days.abs) if days.negative?

    t("credit_cards.due.in_days", count: days)
  end

  # One display rule for credit utilization everywhere it is shown. Usage is
  # floored to one decimal so a balance just below a threshold never displays
  # as having reached it. Values under 1% stay "<1%", and over-limit values
  # keep enough precision to show that the limit is exceeded.
  def credit_card_utilization_label(card)
    percent = card.utilization_percent_precise
    return nil if percent.nil?

    if percent.positive? && percent < 1
      I18n.t("credit_cards.tabs.overview.under_one_percent")
    elsif percent > 100
      ActiveSupport::NumberHelper.number_to_percentage(
        percent.ceil(2),
        precision: 2,
        strip_insignificant_zeros: true,
        locale: I18n.locale
      )
    else
      ActiveSupport::NumberHelper.number_to_percentage(
        percent.floor(1),
        precision: 1,
        strip_insignificant_zeros: true,
        locale: I18n.locale
      )
    end
  end
end
