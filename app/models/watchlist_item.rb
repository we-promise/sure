# A security a family follows without holding it, once per family.
class WatchlistItem < ApplicationRecord
  belongs_to :family
  belongs_to :security

  validates :security_id, uniqueness: { scope: :family_id }

  after_create_commit -> { ImportFollowedSecurityPricesJob.perform_later(security_id) }
end
