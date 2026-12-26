# A security a family follows without holding it, once per family.
class WatchlistItem < ApplicationRecord
  belongs_to :family
  belongs_to :security

  validates :security_id, uniqueness: { scope: :family_id }
end
