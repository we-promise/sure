module Zakat
  module Madhhab
    class Hanafi < Base
      def key = "hanafi"
      def classify(account, settings:) = AccountRules.new(settings).classify(account)
      def deduct_debts? = true            # zakat-rulings.md: Debt deduction, hanafi
      def allows_early_payment? = true    # zakat-rulings.md: Paying zakat early
      def hawl_checker = Hawl             # built by Agent 2
    end
  end
end
