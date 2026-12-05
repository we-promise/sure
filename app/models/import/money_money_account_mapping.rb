# One MoneyMoney account inside a MoneyMoneyImport and where its bookings go:
# into an account the family already has (mappable), into a new one the import
# creates, or nowhere at all. value holds the person's choice as JSON.
#
# The mapping is also the account's identity across imports: a second upload of
# the same database finds the destination the first one wrote into instead of
# creating a second account.
class Import::MoneyMoneyAccountMapping < Import::Mapping
  # The three things a person can decide per MoneyMoney account. "ignore" is
  # available for every row, whether or not a match was found.
  DISPOSITIONS = %w[link new ignore].freeze

  DEFAULTS = {
    "name" => nil,
    "include" => true,
    "target" => nil,
    "disposition" => nil,
    # The account's identity, carried from the converter because `accounts`
    # has no column for it. Only an IBAN is proof that two accounts are the
    # same one: MoneyMoney calls it `Savings` where the bank says `Sparkonto`.
    "iban" => nil,
    "account_number" => nil,
    "bic" => nil
  }.freeze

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
    # The mapping an earlier import of the same family wrote for this source
    # account, so a replacement upload can compare the account it described then
    # with the one it describes now.
    def previous_mapping_for(import, key)
      where(key: key)
        .joins(:import)
        .where(imports: { family_id: import.family_id })
        .where.not(id: nil)
        .order("imports.created_at DESC", :id)
        .first
    end

    def previous_target_for(import, key)
      where(key: key, mappable_type: "Account")
        .joins(:import)
        .where(imports: { family_id: import.family_id })
        .where.not(mappable_id: nil)
        .order("imports.created_at DESC", :id)
        .first
        &.mappable
    end

    # The family's accounts that already answer to this IBAN. An account a
    # bank sync linked keeps its IBAN on the provider account, which this import
    # does not read; `notes` is where this import records the IBAN of the account
    # it creates, and therefore what a second upload matches against.
    #
    # The stored value is compared after normalizing both sides: `notes` keeps the
    # IBAN exactly as MoneyMoney printed it ("AT61 1904 …"), so searching for the
    # ungrouped form missed the account and let a duplicate be created.
    def accounts_with_iban(import, iban)
      normalized = normalize_iban(iban)
      return [] if normalized.blank?

      import.family.accounts
        .where("accounts.notes ILIKE ?", "%IBAN%")
        .select { |account| normalize_iban(stored_iban(account.notes)) == normalized }
        .to_a
    end

    # The IBAN this import wrote into an account's notes, as it was printed.
    def stored_iban(notes)
      notes.to_s.split("·").each do |part|
        return part.strip.sub(/\AIBAN\s+/i, "") if part.strip.match?(/\AIBAN\s+/i)
      end

      nil
    end

    def accounts_with_name(import, name)
      return [] if name.blank?

      import.family.accounts.where(name: name).to_a
    end

    # IBANs are shown grouped and in either case; anything but the letters and
    # digits is decoration.
    def normalize_iban(iban)
      iban.to_s.gsub(/[^0-9A-Za-z]/, "").upcase.presence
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

  def iban
    self.class.normalize_iban(choices["iban"])
  end

  def account_number
    choices["account_number"].to_s.strip.presence
  end

  # Off means: leave this MoneyMoney account out of the import entirely.
  def include?
    ActiveModel::Type::Boolean.new.cast(choices["include"]) != false
  end

  def target
    mappable if mappable_type == "Account"
  end

  # What the person decided for this row. Older rows only know `target` and
  # `include`, so those still decide: an explicit target links, a missing one
  # creates, and an excluded row is ignored.
  def disposition
    stored = choices["disposition"].to_s
    return stored if DISPOSITIONS.include?(stored)

    return "ignore" unless include?
    explicit_new_account? || creates_new? ? "new" : "link"
  end

  # Whether the person actually decided this row. A prepared mapping (the wizard
  # writes name/iban and the DEFAULTS) is not a decision, and an import must not
  # run on top of undecided rows: that is exactly how the first MoneyMoney import
  # created its duplicates, and how a de-selected account came in anyway.
  def decided?
    DISPOSITIONS.include?(choices["disposition"].to_s) ||
      choices["target"].to_s.in?(%w[existing new])
  end

  def link?
    disposition == "link"
  end

  def ignore?
    disposition == "ignore"
  end

  # The person chose "Add as a new account" for this row. An explicit choice
  # wins over finding an account of the same name: that is the whole point of
  # asking.
  def explicit_new_account?
    choices["disposition"] == "new" || choices["target"] == "new"
  end

  # No destination at all, which the wizard has always meant as "create one".
  def creates_new?
    target.nil?
  end

  # Every account that already owns this IBAN, not counting the one this import
  # created for this row: a "new" decision writes the IBAN into the new account's
  # notes, and the summary would then report the account as its own conflict.
  def iban_owners
    return @iban_owners if defined?(@iban_owners)

    @iban_owners = self.class.accounts_with_iban(import, iban)
      .reject { |account| import&.id.present? && account.import_id == import.id }
  end

  # The account that already owns this IBAN, when exactly one does. Two owners
  # are as undecidable as none, so both answer nil.
  def iban_target
    return @iban_target if defined?(@iban_target)

    @iban_target = iban_owners.one? ? iban_owners.first : nil
  end

  # The account this row would most plausibly go into, so the wizard can
  # preselect it: an IBAN match first, then one of the same name. A name match
  # is only ever a visible suggestion — it never decides on its own.
  def suggested_target
    iban_target || name_target
  end

  # Which of the two produced the suggestion, so the wizard can label it.
  def suggestion_source
    return "iban" if iban_target
    return "name" if name_target

    nil
  end

  def name_target
    return @name_target if defined?(@name_target)

    @name_target = begin
      candidates = self.class.accounts_with_name(import, account_name)
      candidates.one? ? candidates.first : nil
    end
  end

  # The account this row would duplicate: present only when the IBAN is already
  # owned elsewhere and the row is not going there. Ignoring the row cannot
  # duplicate anything, so it never conflicts.
  def iban_conflict
    return if ignore? || iban_owners.empty?
    # Creating a second account for an owned IBAN is a duplicate by definition,
    # whatever the row's target says: that is the state the two production
    # duplicates were left in. Two existing owners make it no less of one.
    return iban_owners.first if disposition == "new"
    return if iban_owners.any? { |owner| owner.id == mappable_id }

    iban_owners.first
  end

  def iban_duplicating_new_account?
    disposition == "new" && iban_owners.any?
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
