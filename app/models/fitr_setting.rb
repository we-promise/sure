# One per user: the region and currency Zakat al-Fitr rates are offered for.
# Region stays nil until the user picks one; a suggestion from the family's
# country is never saved on its own.
class FitrSetting < ApplicationRecord
  include Fitr::Validations

  belongs_to :user

  normalizes :region, :currency, with: ->(code) { code.strip.upcase.presence }

  validates_fitr_region :region, allow_nil: true
  validates_fitr_currency :currency, allow_nil: true
end
