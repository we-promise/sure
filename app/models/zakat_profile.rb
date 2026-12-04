# A family's Zakat inputs that cannot be read from its records: the
# anniversary date and the jewellery (R3) and debt (R10) rules. The year, hawl
# method and nisab metal are each user's own choice (User#zakat_options).
class ZakatProfile < ApplicationRecord
  JEWELRY_RULES = %w[exempt zakatable].freeze
  DEBT_RULES = %w[twelve_months full none].freeze

  belongs_to :family

  validates :family_id, uniqueness: true
  validates :jewelry_rule, inclusion: { in: JEWELRY_RULES }
  validates :debt_rule, inclusion: { in: DEBT_RULES }

  def jewelry_zakatable?
    jewelry_rule == "zakatable"
  end
end
