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
    def previous_target_for(import, key)
      where(key: key, mappable_type: "Account")
        .joins(:import)
        .where(imports: { family_id: import.family_id })
        .where.not(mappable_id: nil)
        .order("imports.created_at DESC", :id)
        .first
        &.mappable
    end

    # The family's accounts that already answer to this IBAN. A provider link
    # is the authoritative source (bunq keeps the IBAN as the account number);
    # `notes` is the bridge for rows an earlier import already created, where
    # the IBAN only survives as text.
    # The provider account models that carry an account number. A bank sync's
    # account number is the IBAN for bunq and the closest thing to it for the
    # others, so every one of them is consulted — not just the bank this fork
    # happens to use.
    PROVIDER_ACCOUNT_MODELS = %w[BunqAccount IndexaCapitalAccount SnaptradeAccount].freeze

    # The family's accounts that already answer to this IBAN. A provider link
    # is the authoritative source (bunq keeps the IBAN as the account number);
    # `notes` is the bridge for rows an earlier import already created, where
    # the IBAN only survives as text.
    def accounts_with_iban(import, iban)
      normalized = normalize_iban(iban)
      return [] if normalized.blank?

      provider_ids = provider_account_ids_with(normalized)
      by_provider = if provider_ids.empty?
        []
      else
        import.family.accounts.where(id: provider_ids).to_a
      end

      by_notes = import.family.accounts
        .where("accounts.notes ILIKE ?", "%IBAN #{normalized}%")
        .to_a

      (by_provider + by_notes).uniq
    end

    # Resolved through `account_providers` rather than each provider's own
    # association, because the link is what every provider type shares.
    def provider_account_ids_with(normalized)
      PROVIDER_ACCOUNT_MODELS.flat_map do |type|
        model = type.safe_constantize
        next [] if model.nil? || !model.column_names.include?("account_number")

        # Compared in Ruby: the provider models differ in collation, storage
        # and encryption of their number columns, and a family has a handful of
        # provider accounts, not thousands.
        provider_ids = model.pluck(:id, :account_number)
          .select { |_id, number| normalize_iban(number) == normalized }
          .map(&:first)
        next [] if provider_ids.empty?

        AccountProvider.where(provider_type: type, provider_id: provider_ids).pluck(:account_id)
      end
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

  # The account that already owns this IBAN, when exactly one does. Two owners
  # are as undecidable as none, so both answer nil.
  def iban_target
    return @iban_target if defined?(@iban_target)

    @iban_target = begin
      candidates = self.class.accounts_with_iban(import, iban)
      candidates.one? ? candidates.first : nil
    end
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
    owner = iban_target
    return if owner.nil? || ignore?
    # Creating a second account for an owned IBAN is a duplicate by definition,
    # whatever the row's target says: that is the state the two production
    # duplicates were left in.
    return owner if disposition == "new"
    return if mappable_id == owner.id

    owner
  end

  def iban_duplicating_new_account?
    disposition == "new" && iban_target.present?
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
