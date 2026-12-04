# The last result a user saw under a given profile. It is never a source of
# truth: Zakat::ChangeTracker compares it with a fresh calculation to explain
# what changed since the previous visit.
class ZakatSnapshot < ApplicationRecord
  belongs_to :user

  validates :profile_key, :currency, :computed_at, presence: true
  validates :total, numericality: true
end
