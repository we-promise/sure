class ContributionLimitAccount < ApplicationRecord
  belongs_to :contribution_limit
  belongs_to :account

  validates :account_id, uniqueness: true
  validate :account_must_be_family_investment

  private
    def account_must_be_family_investment
      return if account.nil? || contribution_limit.nil?
      return if account.family_id == contribution_limit.family_id && account.accountable_type == "Investment"

      errors.add(:account, :not_family_investment)
    end
end
