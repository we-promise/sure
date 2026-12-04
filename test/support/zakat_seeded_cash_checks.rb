module ZakatSeededCashChecks
  # The QA scenario counts one USD savings account. Gold is fixed at $100/g
  # so the expected threshold and amount can be checked independently.
  def check_seeded_cash(balances)
    assert_operator balances.values.uniq.size, :>, 2, "expected a changing savings balance"
    dates = balances.keys.sort
    assert_equal (dates.first..dates.last).count, dates.size, "missing daily savings balances"

    threshold = 8_500
    days_above = 0
    anniversaries = []
    dates.each do |date|
      days_above = balances.fetch(date) >= threshold ? days_above + 1 : 0
      # The first qualifying date is day zero. Day 354 is the anniversary.
      anniversaries << date if days_above > 1 && ((days_above - 1) % 354).zero?
    end

    series = balances.transform_values { |amount| Money.new(amount, "USD") }
    price = Money.new(100, "USD")
    tracker = Zakat::HawlTracker.new(wealth_by_date: series, price_by_date: price,
      method: :majority, calendar: Zakat::LunarCalendar, nisab_metal: :gold)
    assert_equal anniversaries, tracker.completed_hawls.map(&:end_date)

    positive_change = dates.reverse_each.find do |date|
      balances.fetch(date).positive? && balances[date - 1] != balances[date]
    end
    assert positive_change, "expected a positive balance on at least one day"
    checkpoints = [ positive_change, dates.find { |date| balances.fetch(date) >= threshold } ]
    checkpoints.concat([ anniversaries.last - 1, anniversaries.last ]) if anniversaries.any?
    checkpoints.compact.uniq.each do |date|
      balance = balances.fetch(date)
      line = Zakat::Line.new(label: "Savings", kind: :asset, amount: series.fetch(date), rule_key: :cash)
      result = Zakat::Calculator.new(lines: [ line ], price_per_gram: price, currency: "USD",
        hawl: tracker.hawl_on(date), as_of: date, calendar: :lunar, hawl_method: :majority, nisab_metal: :gold)
      projection = balance >= threshold ? balance.to_d / 40 : 0
      assert_equal Money.new(projection, "USD"), result.amount_if_due, "projection on #{date}"
      assert_equal Money.new(anniversaries.include?(date) ? projection : 0, "USD"), result.due, "due on #{date}"
    end
  end
end
