class AccountShare < ApplicationRecord
  belongs_to :account
  belongs_to :user

  PERMISSIONS = %w[full_control read_write read_only].freeze
  # Share tiers that may annotate (category, tags, notes, merchant); owners
  # always can. Single source for the per-account check and bulk scopes.
  ANNOTATE_PERMISSIONS = %w[full_control read_write].freeze
  # Fields those annotate-only tiers may change: notes on the entry, and
  # category, merchant and tags on its transaction. Single-entry edits and
  # bulk edits both filter through these lists.
  ANNOTATE_ENTRY_ATTRIBUTES = %i[notes].freeze
  ANNOTATE_TRANSACTION_ATTRIBUTES = %i[category_id merchant_id tag_ids].freeze

  validates :permission, inclusion: { in: PERMISSIONS }
  validates :user_id, uniqueness: { scope: :account_id }
  validate :cannot_share_with_owner
  validate :user_in_same_family

  scope :with_permission, ->(permission) { where(permission: permission) }

  # Changes whenever a share granting or revoking the user's access is created,
  # updated or destroyed, for the cache keys of results scoped to the accounts
  # they may see. nil without a user: nothing is scoped then.
  #
  # Includes the row count as well as `max(updated_at)`, because deleting a
  # share that is not the most recent one would not move `max(updated_at)`.
  # Both come from a single query.
  def self.access_version(user)
    return unless user

    count, max_updated_at = where(user: user)
      .pick(Arel.sql("count(*)"), Arel.sql("extract(epoch from max(updated_at))"))
    "#{count}-#{max_updated_at&.to_f}"
  end

  def full_control?
    permission == "full_control"
  end

  def read_write?
    permission == "read_write"
  end

  def read_only?
    permission == "read_only"
  end

  def can_annotate?
    permission.in?(ANNOTATE_PERMISSIONS)
  end

  def can_edit?
    full_control?
  end

  private

    def cannot_share_with_owner
      if account && user && account.owner_id == user_id
        errors.add(:user, "is already the owner of this account")
      end
    end

    def user_in_same_family
      if account && user && user.family_id != account.family_id
        errors.add(:user, "must be in the same family")
      end
    end
end
