require_relative 'rules/shafii'
module Zakat
  class RuleClassifier
    CURRENCIES = %w[ILS JOD USD].freeze
    def initialize(rules: Rules::Shafii.new)
      @rules = rules
    end
    # Explicit zakat category, not an inferred Sure account type.
    def call(kind:, permissible_personal_use: nil)
      { category: kind.to_s, status: @rules.classify(kind, permissible_personal_use: permissible_personal_use) }
    end
  end
end

