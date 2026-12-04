# Builds a small, isolated household for zakat tests: one user who opted in
# to preview features, cash accounts with balance rows on chosen days, and
# hand-entered metal prices, so every figure in an assertion can be worked
# out by hand.
module ZakatTestHelper
  def zakat_user(currency: "USD")
    family = Family.create!(name: "Zakat Family", currency: currency, locale: "en", date_format: "%Y-%m-%d")
    family.users.create!(
      email: "zakat-#{SecureRandom.hex(4)}@example.com",
      password: "zakat-test-password-1",
      password_confirmation: "zakat-test-password-1",
      preferences: { "preview_features_enabled" => true }
    )
  end

  # balances: { date => amount }. Days without a row carry the last balance.
  def zakat_cash_account(user, balances:, name: "Savings", currency: user.family.primary_currency_code)
    account = user.family.accounts.create!(
      name: name, accountable: Depository.new, balance: balances.values.last, currency: currency, owner: user
    )
    balances.each do |date, amount|
      account.balances.create!(
        date: date, balance: amount, cash_balance: amount, start_cash_balance: amount, start_non_cash_balance: 0, currency: currency
      )
    end
    account
  end

  def zakat_prices(user, gold:, silver:, on: 3.years.ago.to_date, currency: user.family.primary_currency_code)
    { "gold" => gold, "silver" => silver }.each do |metal, price|
      ZakatMetalPrice.create!(
        family: user.family, metal: metal, currency: currency, date: on, price_per_gram: price, source: ZakatMetalPrice::MANUAL_SOURCE
      )
    end
  end

  def zakat_result(user, madhab:, as_of: Date.current)
    Zakat::Calculator.new(Zakat::Dataset.new(user: user, as_of: as_of), profile: Zakat::Profile.new(madhab: madhab)).result
  end
end
