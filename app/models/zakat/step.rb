# One line of the "how we calculated" explanation. Params stay as Money, dates
# and numbers so the page can format them for the viewer's locale.
Zakat::Step = Data.define(:key, :params, :rule_key) do
  def initialize(key:, params: {}, rule_key: nil)
    super(key: key.to_sym, params:, rule_key: rule_key&.to_sym)
  end

  def message
    I18n.t("zakat.steps.#{key}", **formatted_params)
  end

  def rule_id
    rule_key && Zakat::Rules.rule_id(rule_key)
  end

  private
    def formatted_params
      params.transform_values do |value|
        case value
        when Money then value.format
        when Date then I18n.l(value, format: :long)
        when BigDecimal then "#{(value * 100).round(3).to_s('F')}%"
        when Symbol then I18n.t("zakat.terms.#{value}")
        else value
        end
      end
    end
end
