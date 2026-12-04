require "test_helper"
require_relative "../support/zakat_seeded_cash_checks"

class ZakatSeededDemoTest < ActiveSupport::TestCase
  include ZakatSeededCashChecks

  test "the calculator follows the generated family's daily savings balances" do
    seed = Integer(ENV.fetch("SEED") { SecureRandom.random_number(1_000_000_000).to_s }, 10)
    date = Date.new(2026, 12, 4)
    puts "Zakat demo QA: SEED=#{seed} generation date=#{date}"
    travel_to(date.noon) do
      email = "zakat-demo-qa@example.com"
      Demo::Generator.new(seed: seed).generate_default_data!(skip_clear: true, email: email)
      family = User.find_by!(email: email).family
      savings = family.accounts.find_by!(accountable_type: "Depository", name: "Marcus High-Yield Savings", currency: "USD")
      assert savings.entries.transactions.exists?
      payments = family.zakat_payments.order(:paid_on)
      expenses = savings.entries.transactions.where(name: "Zakat payment").order(:date)
      assert_equal 3, payments.size
      assert_equal payments.pluck(:paid_on, :amount, :currency), expenses.pluck(:date, :amount, :currency)
      balances = savings.balances.where(currency: "USD").order(:date).pluck(:date, :balance).to_h
      check_seeded_cash(balances)
    end
  end
end
