class Zakat::Payment < ApplicationRecord
  KINDS = %w[payment advance].freeze

  belongs_to :user
  belongs_to :entry, optional: true

  validates :amount, numericality: { greater_than: 0 }
  validates :currency, :paid_on, presence: true
  validates :kind, inclusion: { in: KINDS }
  validate :entry_accessible_by_user

  def amount_money
    Money.new(amount, currency)
  end

  private
    def entry_accessible_by_user
      return if entry.nil? || user.nil?
      return if Account.accessible_by(user).where(id: entry.account_id).exists?

      errors.add(:entry, :invalid)
    end
end
