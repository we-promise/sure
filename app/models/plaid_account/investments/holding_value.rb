# Institutions quote some fixed income as a percent of par and some as a
# fraction of it, so quantity * institution_price can be 100x the position.
# institution_value is the position's value either way.
#
# Returns nil when the holding can't be valued, so the holdings import and the
# brokerage cash calculation skip the same holdings.
module PlaidAccount::Investments::HoldingValue
  def self.position_value(plaid_holding)
    quantity = parse_decimal(plaid_holding["quantity"])
    institution_price = parse_decimal(plaid_holding["institution_price"])
    institution_value = parse_decimal(plaid_holding["institution_value"])

    return nil if quantity.nil?
    return institution_value if institution_value&.nonzero? && quantity.nonzero?
    return nil if institution_price.nil?

    quantity * institution_price
  end

  def self.parse_decimal(value)
    return nil if value.nil?

    case value
    when BigDecimal
      value
    when String
      BigDecimal(value)
    when Numeric
      BigDecimal(value.to_s)
    else
      nil
    end
  rescue ArgumentError => e
    Rails.logger.error("Failed to parse Plaid holding decimal value: #{value.inspect} - #{e.message}")
    nil
  end
end
