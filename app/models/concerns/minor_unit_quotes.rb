# Providers may quote prices in pence while cash and securities use pounds.
module MinorUnitQuotes
  MINOR_UNIT_CURRENCIES = {
    "GBX" => { currency: "GBP", multiplier: BigDecimal("0.01") }
  }.freeze

  private

    def normalize_minor_units(currency_code, *amounts)
      conversion = MINOR_UNIT_CURRENCIES[currency_code.to_s.upcase]
      return [ currency_code, *amounts ] unless conversion

      [ conversion[:currency], *amounts.map { |amount| amount && amount * conversion[:multiplier] } ]
    end
end
