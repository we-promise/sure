# How the user wants one account to count for Zakat (R2–R10). "auto" leaves
# the choice to Zakat::AccountClassifier; zakatable_percent applies to the
# partial-investment and retirement treatments (R5, R6).
class ZakatAccountSetting < ApplicationRecord
  DEBT_TREATMENTS = %w[debt_short_term debt_long_term].freeze
  ASSET_TREATMENTS = %w[cash gold_silver jewelry trade_goods investment_full investment_partial
                        retirement_accessible personal_use rental].freeze
  TREATMENTS = [ "auto", *ASSET_TREATMENTS, "exempt", *DEBT_TREATMENTS ].freeze

  belongs_to :account

  validates :account_id, uniqueness: true
  validates :treatment, inclusion: { in: TREATMENTS }
  validates :zakatable_percent, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 100 }, allow_nil: true
  validate :treatment_fits_account

  private
    # A debt treatment on an asset, or an asset treatment on a debt, would
    # flip the sign of the account in the Zakat total.
    def treatment_fits_account
      return if account.nil?

      allowed = account.liability? ? [ "auto", "exempt", *DEBT_TREATMENTS ] : [ "auto", "exempt", *ASSET_TREATMENTS ]
      errors.add(:treatment, :inclusion, value: treatment) unless allowed.include?(treatment)
    end
end
