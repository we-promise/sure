# One MoneyMoney account inside a MoneyMoneyImport and where its bookings go:
# into an account the family already has (mappable), or into a new one the
# import creates. value holds the person's choice as JSON.
#
# The mapping is also the account's identity across imports: a second upload of
# the same database finds the destination the first one wrote into instead of
# creating a second account.
class Import::MoneyMoneyAccountMapping < Import::Mapping
  DEFAULTS = { "name" => nil, "include" => true }.freeze

  serialize :value, coder: JSON

  validates :key, presence: true, uniqueness: { scope: [ :import_id, :type ] }
  validate :target_belongs_to_the_family

  class << self
    # Every account a MoneyMoney account may be merged into. A provider-synced
    # account is included on purpose: the whole point is to import the
    # bookings a bank sync already delivered instead of duplicating them.
    def target_accounts_for(import)
      import.family.accounts.alphabetically
    end

    # The destination an earlier import of the same family chose for this
    # MoneyMoney account, so a fresh upload does not start from nothing.
    def previous_target_for(import, key)
      where(key: key, mappable_type: "Account")
        .joins(:import)
        .where(imports: { family_id: import.family_id })
        .where.not(mappable_id: nil)
        .order("imports.created_at DESC", :id)
        .first
        &.mappable
    end
  end

  def choices
    DEFAULTS.merge(value.is_a?(Hash) ? value.slice(*DEFAULTS.keys) : {})
  end

  def choices=(attributes)
    self.value = choices.merge(attributes.to_h.stringify_keys.slice(*DEFAULTS.keys))
  end

  # The name MoneyMoney gave the account, for the mapping table.
  def account_name
    choices["name"].to_s.strip.presence || key
  end

  # Off means: leave this MoneyMoney account out of the import entirely.
  def include?
    ActiveModel::Type::Boolean.new.cast(choices["include"]) != false
  end

  def target
    mappable if mappable_type == "Account"
  end

  def selectable_values
    self.class.target_accounts_for(import).map { |account| [ account.name, account.id ] }
  end

  def values_count
    1
  end

  def mappable_class
    Account
  end

  # Accounts are created by the import itself, not ahead of it.
  def create_mappable!
  end

  private
    def target_belongs_to_the_family
      return if mappable.nil?

      errors.add(:mappable, :invalid) unless mappable.is_a?(Account) && mappable.family_id == import.family_id
    end
end
