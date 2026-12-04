module Zakat
  module Madhhab
    # Every madhhab rule set implements these. Add new policy methods here only
    # when a second madhhab needs them.
    class Base
      def key = raise(NotImplementedError)
      def classify(account, settings:) = raise(NotImplementedError) # -> Array<Zakat::Line>
      def deduct_debts? = raise(NotImplementedError)
      def allows_early_payment? = raise(NotImplementedError)
      def hawl_checker = raise(NotImplementedError) # -> class with .new(accounts:, currency:, zakat_date:, nisab_on:)
    end
  end
end
