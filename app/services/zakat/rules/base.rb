module Zakat
  module Rules
    class Base
      def rate = raise(NotImplementedError)
      def classify(kind, permissible_personal_use: nil) = raise(NotImplementedError)
      def debt_deductible? = raise(NotImplementedError)
    end
  end
end
