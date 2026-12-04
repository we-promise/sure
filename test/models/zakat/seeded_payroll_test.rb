require "test_helper"
require_relative "../../support/zakat_seeded_cash_checks"

class Zakat::SeededPayrollTest < ActiveSupport::TestCase
  include ZakatSeededCashChecks

  # Use the demo's payroll and savings amounts as generated. Capture its
  # transfers in memory so this focused engine test doesn't need a database.
  class PayrollSavings < Demo::Generator
    def daily_balances
      @chase_checking = :checking
      @marcus_savings = :savings
      @deposits = Hash.new(0)
      generate_salary_history!
      balance = 0
      (3.years.ago.to_date..Date.current).to_h do |day|
        balance += @deposits[day]
        [ day, balance ]
      end
    end

    private
      def create_transfer!(from, to, amount, _name, date)
        @deposits[date] += amount if from == :checking && to == :savings
      end

      def create_transaction!(account, amount, _name, _category, date)
        @deposits[date] -= amount if account == :savings
      end
  end

  test "seeded payroll savings reproduce and match the Zakat calculation" do
    seed = Integer(ENV.fetch("SEED") { SecureRandom.random_number(1_000_000_000).to_s }, 10)
    puts "Zakat payroll QA: SEED=#{seed} generation date=2026-12-04"
    travel_to(Time.utc(2026, 12, 4, 12)) do
      balances = PayrollSavings.new(seed: seed).daily_balances
      assert_equal balances, PayrollSavings.new(seed: seed).daily_balances
      check_seeded_cash(balances)
    end
  end
end
