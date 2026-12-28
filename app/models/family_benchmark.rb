# A security a family compares its portfolio against. At most one row per
# family is primary: the single series a "vs benchmark" figure reads. A partial
# unique index on family_id holds that rule in the database.
class FamilyBenchmark < ApplicationRecord
  belongs_to :family
  belongs_to :security

  validates :security_id, uniqueness: { scope: :family_id }

  after_create_commit -> { ImportFollowedSecurityPricesJob.perform_later(security_id) }

  # Clears the family's current primary and sets this one in one transaction,
  # so the family never has two primaries, and keeps its old one if this save
  # fails. The family row lock serialises concurrent calls: without it, a second
  # call's clear cannot see the first's uncommitted primary, and its save trips
  # the unique index. The write is forced: a stale copy that still reads primary
  # would otherwise skip its UPDATE after another call demoted it.
  def make_primary!
    transaction do
      family.lock!
      family.benchmarks.where(primary: true).where.not(id: id).update_all(primary: false, updated_at: Time.current)
      primary_will_change!
      update!(primary: true)
    end
  end
end
