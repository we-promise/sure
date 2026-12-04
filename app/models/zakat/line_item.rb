# One account's contribution to zakat on the assessment date, with everything
# needed to explain it: value, exchange rate, treatment, weight, ownership,
# the rule applied and any warnings.
Zakat::LineItem = Data.define(
  :account_id, :account_name, :accountable_type, :subtype, :kind,
  :treatment, :default_treatment, :needs_review, :rule,
  :native_amount, :native_currency, :fx_rate,
  :value, :cash_value, :weight, :ownership, :zakatable, :zakat,
  :custom, :warnings
) do
  # kind: :asset or :debt. For debts, zakatable is the (negative) deduction.
  def asset? = kind == :asset
  def debt? = kind == :debt
  def counted? = zakatable.to_d.nonzero?

  def as_json(*)
    {
      account_id: account_id,
      account_name: account_name,
      accountable_type: accountable_type,
      subtype: subtype,
      kind: kind,
      treatment: treatment,
      default_treatment: default_treatment,
      needs_review: needs_review,
      rule_id: rule.id,
      rule_title: rule.title,
      native_amount: native_amount&.to_f,
      native_currency: native_currency,
      fx_rate: fx_rate&.to_f,
      value: value&.to_f,
      cash_value: cash_value&.to_f,
      weight: weight.to_f,
      ownership: ownership.to_f,
      zakatable: zakatable.to_f,
      zakat: zakat.to_f,
      custom: custom,
      warnings: warnings
    }
  end
end
