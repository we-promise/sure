# One user's answers about one account they can open. Answers are per user:
# two people sharing an account can answer differently.
class ZakahAccountSetting < ApplicationRecord
  ASSET_KINDS = {
    "Investment" => %w[trading long_term_fixed mutual_fund unknown],
    "Property" => %w[for_resale not_for_resale],
    "OtherAsset" => %w[savings_gold worn_jewelry other]
  }.freeze
  DEBT_OFFSETS = %w[personal_need surplus].freeze

  belongs_to :user
  belongs_to :account

  enum :asset_kind, ASSET_KINDS.values.flatten.index_by(&:itself), prefix: true, validate: { allow_nil: true }
  enum :debt_offset, DEBT_OFFSETS.index_by(&:itself), prefix: true, validate: { allow_nil: true }

  validates :account_id, uniqueness: { scope: :user_id }
  validates :interest_amount, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validate :account_accessible_by_user
  validate :asset_kind_fits_account_type

  # The only read path. Rows for accounts the user can no longer open drop
  # out, and come back if access is granted again. Never use owner_id: a
  # backfill made the admin the owner of all older accounts.
  scope :accessible_for, ->(user) { where(user: user, account_id: user.accessible_accounts.select(:id)) }
  # Not `included`: a class method by that name would override Module#included.
  scope :counted, -> { where(included: true) }
  # Only accounts the balance sheet shows: a disabled or deleted account drops
  # out, like one whose share was revoked.
  scope :visible, -> { joins(:account).merge(Account.visible) }

  private
    def account_accessible_by_user
      return if user.nil? || account.nil?

      # An unsaved account has no id, so it can't pass: belongs_to would save it first.
      errors.add(:account, :inaccessible) unless user.accessible_accounts.exists?(account.id)
    end

    def asset_kind_fits_account_type
      return if account.nil? || !self.class.asset_kinds.key?(asset_kind)

      errors.add(:asset_kind, :wrong_account_type) unless ASSET_KINDS.fetch(account.accountable_type, []).include?(asset_kind)
    end
end
