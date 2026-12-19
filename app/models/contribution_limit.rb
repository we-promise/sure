# A family's yearly cap on deposits into a set of tax-advantaged investment
# accounts (an ISA allowance, TFSA room). The amount is the user's own figure,
# since most room is personal (carried forward, or based on income).
class ContributionLimit < ApplicationRecord
  belongs_to :family
  has_many :contribution_limit_accounts, dependent: :destroy
  has_many :accounts, through: :contribution_limit_accounts

  validates :name, presence: true
  validates :amount, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :currency, presence: true
  validates :year_start_month, inclusion: { in: 1..12 }
  validates :year_start_day, inclusion: { in: 1..31 }
  validate :year_start_must_fall_in_every_year

  # Limits whose every account +user+ can access, as /accounts lists them, so
  # a limit never names an account or its deposits to a member who cannot see it.
  scope :visible_to, ->(user) {
    hidden = ContributionLimitAccount
      .where.not(account_id: Account.accessible_by(user).select(:id))
      .select(:contribution_limit_id)

    where(family_id: user.family_id).where.not(id: hidden)
  }

  def tax_year_range(as_of)
    start = Date.new(as_of.year, year_start_month, year_start_day)
    start = start.prev_year if as_of < start
    start..(start.next_year - 1.day)
  end

  private
    # 29 February is refused: a tax year has to start on the same day each year.
    def year_start_must_fall_in_every_year
      return if Date.valid_date?(2001, year_start_month.to_i, year_start_day.to_i)

      errors.add(:year_start_day, :invalid)
    end
end
