class Zakat::Profile < ApplicationRecord
  MADHABS = %w[shafii hanafi].freeze
  NISAB_STANDARDS = %w[gold silver].freeze
  CALENDARS = %w[hijri gregorian].freeze
  LONG_DEBT_POLICIES = %w[current_installment twelve_months].freeze
  STOCKS_METHODS = %w[proxy full dividends_only].freeze

  HIJRI_RATE = BigDecimal("0.025")
  # AAOIFI solar-year figure (2.5% scaled by the solar/lunar year ratio).
  GREGORIAN_RATE = BigDecimal("0.02577")

  belongs_to :user
  belongs_to :interest_category, class_name: "Category", optional: true

  validates :madhab, inclusion: { in: MADHABS }
  validates :nisab_standard, inclusion: { in: NISAB_STANDARDS }
  validates :calendar, inclusion: { in: CALENDARS }
  validates :long_debt_policy, inclusion: { in: LONG_DEBT_POLICIES }
  validates :stocks_method, inclusion: { in: STOCKS_METHODS }
  validates :stocks_zakatable_pct, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 100 }
  validate :interest_category_belongs_to_family

  def rate
    calendar == "gregorian" ? GREGORIAN_RATE : HIJRI_RATE
  end

  def hawl_length
    calendar == "gregorian" ? 365 : 354
  end

  def policy(override = nil)
    Zakat::Madhab.for(MADHABS.include?(override.to_s) ? override : madhab)
  end

  private
    def interest_category_belongs_to_family
      return if interest_category.nil? || interest_category.family_id == user&.family_id

      errors.add(:interest_category, :invalid)
    end
end
