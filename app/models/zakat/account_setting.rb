class Zakat::AccountSetting < ApplicationRecord
  CATEGORIES = %w[
    cash investment_long_term investment_trading retirement crypto
    gold_savings gold_jewelry silver trade_goods receivable
    residence rental long_term_property personal_use
    debt_current debt_long_term exempt
  ].freeze
  KARATS = [ 18, 21, 22, 24 ].freeze

  belongs_to :user
  belongs_to :account

  # Fields hidden for the chosen category still submit an empty string.
  normalizes :category, :receivable_strength, :exclusion_reason, with: ->(value) { value.presence }

  validates :account_id, uniqueness: { scope: :user_id }
  validates :category, inclusion: { in: CATEGORIES }, allow_nil: true
  validates :metal_karat, inclusion: { in: KARATS }, allow_nil: true
  validates :receivable_strength, inclusion: { in: %w[strong weak] }, allow_nil: true
  validates :ownership_pct, :zakatable_pct, :retirement_deduction_pct,
            numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 100 }, allow_nil: true
  validates :metal_weight_grams, :monthly_installment,
            numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validate :account_accessible_by_user

  # Owned accounts count in full; accounts shared in by someone else count
  # only once the user states their share, so a household is not counted twice.
  def effective_ownership_pct
    return ownership_pct if ownership_pct.present?

    self.class.default_ownership_pct(account, user)
  end

  def self.default_ownership_pct(account, user)
    return BigDecimal("100") if account.owner_id == user.id
    return BigDecimal("100") if account.owner_id.nil? && user.admin?

    BigDecimal("0")
  end

  private
    def account_accessible_by_user
      return if account.nil? || user.nil?
      return if Account.accessible_by(user).where(id: account_id).exists?

      errors.add(:account, :invalid)
    end
end
