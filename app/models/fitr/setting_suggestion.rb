# What to suggest while the user's Fitr setting is empty: the family's
# country and currency. The form shows them; nothing is saved until the user
# saves the form.
class Fitr::SettingSuggestion
  attr_reader :region, :currency

  def initialize(family)
    region = family&.country.to_s.upcase
    currency = family&.currency.to_s.upcase
    @region = region if Fitr::Validations.known_region?(region)
    @currency = currency if Fitr::Validations.known_currency?(currency)
  end
end
