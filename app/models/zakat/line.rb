# One amount that goes into a Zakat calculation: an asset counted towards
# wealth, or a debt subtracted from it. `amount` is what is counted after the
# account's treatment is applied, always positive and in the calculation's
# currency. `rule_key` names the Zakat::Rules section that decided it.
Zakat::Line = Data.define(:label, :amount, :kind, :rule_key, :note, :source) do
  def initialize(label:, amount:, kind:, rule_key:, note: nil, source: nil)
    kind = kind.to_sym
    raise ArgumentError, "Unknown Zakat line kind: #{kind.inspect}" unless %i[asset deduction].include?(kind)
    raise ArgumentError, "Zakat line amount must be Money" unless amount.is_a?(Money)
    raise ArgumentError, "Zakat line amount cannot be negative" if amount.negative?

    Zakat::Rules.rule(rule_key)

    super(label:, amount:, kind:, rule_key: rule_key.to_sym, note:, source:)
  end

  def asset?
    kind == :asset
  end

  def deduction?
    kind == :deduction
  end
end
