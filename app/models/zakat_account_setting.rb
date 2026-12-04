# How one user treats one account for zakat. Blank columns fall back to the
# defaults Zakat::AccountTreatment derives from the account's type.
class ZakatAccountSetting < ApplicationRecord
  belongs_to :user
  belongs_to :account

  validates :treatment, inclusion: { in: -> (_) { Zakat::AccountTreatment::TREATMENTS } }, allow_nil: true
  validates :zakatable_percent, :ownership_percent,
            numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 100 }, allow_nil: true
  validates :annual_due_amount, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :account_id, uniqueness: { scope: :user_id }
  validate :account_accessible_to_user

  private
    def account_accessible_to_user
      return if user.nil? || account.nil?
      return if Account.accessible_by(user).exists?(account.id)

      errors.add(:account, :invalid)
    end
end
