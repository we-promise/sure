# Imports MoneyMoney's SQLCipher database.
#
# The passphrase is used while the upload is converted and is never stored: the
# import keeps the converted records, so the background ImportJob never needs
# the database or the passphrase again. See MoneyMoneyImport::Source for how
# the passphrase reaches sqlcipher.
class MoneyMoneyImport < Import
  class ConversionError < StandardError; end

  # The database is ~15 MB for 11k bookings, so it cannot ride on
  # Import::MAX_CSV_SIZE.
  MAX_DATABASE_SIZE = 64.megabytes

  # Browsers report the encrypted file inconsistently; it is never parsed
  # before sqlcipher authenticates it, so the type is only a hint.
  ALLOWED_DATABASE_MIME_TYPES = %w[
    application/vnd.sqlite3
    application/x-sqlite3
    application/x-sqlite
    application/octet-stream
  ].freeze

  # The legacy `target` flag each disposition stores, so a row written by this
  # version still reads correctly for anything that only knows `target`.
  TARGET_FLAGS = { "link" => "existing", "new" => "new", "ignore" => nil }.freeze

  # What `entries.source` records for the rows this import creates. Provider
  # rows keep their own provider source, which is what makes the two
  # distinguishable after the fact: a re-import adopts a provider row and leaves
  # its name to the sync that owns it, while the one-off backfill for this
  # naming change only rewrites the rows this import created — the ones whose
  # source is exactly this constant.
  ENTRY_SOURCE = "moneymoney".freeze

  # Matched entry ids are kept in the summary so "which rows did this import
  # write into?" is answerable without re-running the match. The cap keeps the
  # JSON bounded; the count stays exact either way.
  MATCHED_ENTRY_ID_LIMIT = 5_000

  # Transient: set from the import form, consumed by attach_database!, and
  # dropped with the request. Deliberately not a column, so it cannot be
  # persisted or read back.
  attr_accessor :password

  def self.max_database_size
    MAX_DATABASE_SIZE
  end

  def requires_csv_workflow?
    false
  end

  def column_keys
    []
  end

  def required_column_keys
    []
  end

  def mapping_steps
    []
  end

  def csv_template
    nil
  end

  # Nothing has been imported until the upload has been converted, and nothing
  # may be imported until every account has a decision: publishing past the
  # account step silently imported all 19 accounts once, including one the person
  # had switched off.
  def publishable?
    raw_file_str.present? && account_decisions_saved?
  end

  def account_decisions_saved?
    account_mappings.all?(&:decided?) && every_source_account_has_its_mapping?
  end

  # A mapping is destroyed with the account it links to (`dependent: :destroy`),
  # so deleting a destination leaves the source account without any decision.
  # Counting only the remaining mappings let the publish through, and the
  # importer then fell back to a name match or created an account nobody chose.
  def every_source_account_has_its_mapping?
    keys = parsed_records.filter_map do |record|
      record.dig("data", "id") if record["type"] == "Account"
    end.compact

    account_mappings.where(key: keys).count == keys.size
  end

  def inspected?
    raw_file_str.present?
  end

  def conversion_missing?
    raw_file_str.blank?
  end

  # Reads the encrypted database and stores the converted records, so the
  # passphrase is never needed after this call.
  def attach_database!(io:, password:)
    records, source_summary = convert(io, password)
    # The counters are persisted, not just computed: they are what the user reads
    # to see what a MoneyMoney rule could not express, so keeping them in memory
    # only would hide them behind the job boundary.
    update!(raw_file_str: ndjson(records), summary: summary.merge("source" => source_summary))
    prepare_account_mappings!
    records
  end

  # Where each MoneyMoney account's bookings go. An empty target means the
  # import creates the account.
  def account_mappings
    mappings.where(type: "Import::MoneyMoneyAccountMapping")
  end

  def ordered_account_mappings
    account_mappings.includes(:mappable).to_a
  end

  # One row per MoneyMoney account in the uploaded database. A fresh upload
  # starts from the destination an earlier one chose, and keeps any choice
  # already made on this import so a re-upload does not ask again.
  def prepare_account_mappings!
    accounts = parsed_records.select { |record| record["type"] == "Account" }

    transaction do
      keys = accounts.map { |record| record.dig("data", "id") }.compact
      account_mappings.where.not(key: keys).destroy_all

      accounts.each do |record|
        data = record["data"]
        mapping = account_mappings.find_or_initialize_by(key: data["id"])
        # The row keeps its MoneyMoney id across uploads, but a replacement database
        # can put a different account under it. A decision and a target made for
        # the old account must not carry over to the new one.
        # A fresh upload has no stored choices yet: what the earlier upload said
        # about this row id is on its mapping, not on this one.
        earlier = Import::MoneyMoneyAccountMapping.previous_mapping_for(self, data["id"])
        previous_iban = Import::MoneyMoneyAccountMapping.normalize_iban(
          earlier&.choices&.dig("iban") || mapping.choices["iban"]
        )
        incoming_iban = Import::MoneyMoneyAccountMapping.normalize_iban(data["iban"])
        other_account = previous_iban.present? && incoming_iban.present? && previous_iban != incoming_iban

        mapping.choices = {
          "name" => data["name"],
          # The identity of the account, so the wizard can compare it with what
          # the family already has instead of guessing from the name.
          "iban" => data["iban"],
          "account_number" => data["account_number"],
          "bic" => data["bic"]
        }
        if other_account
          mapping.mappable = nil
          mapping.choices = mapping.choices.merge("disposition" => nil, "target" => nil)
        end
        # An IBAN match is proof that these are the same account, so it is safe
        # to preselect it — and it is the better proof than the earlier target of
        # a row id. A name match is only a suggestion the person still has to
        # see, and stays in the wizard for them to accept.
        mapping.mappable ||= mapping.iban_target
        # The earlier target described the account this row id used to be, so it
        # is only a suggestion while the row still describes that account.
        mapping.mappable ||= Import::MoneyMoneyAccountMapping.previous_target_for(self, data["id"]) unless other_account
        mapping.save!
      end
    end
  end

  # Saves the person's choices, keyed by mapping ID: where this MoneyMoney
  # account's bookings go, or that they go nowhere. Everything is checked
  # before anything is written, so a rejected row cannot leave half a
  # configuration behind.
  #
  # `require_disposition` is what the wizard sets: the form asks for an explicit
  # link / create / ignore per account, and a row nobody decided must not become
  # "create" just because the select was left alone. Programmatic callers keep
  # the older meaning (an empty destination creates one).
  def apply_account_choices!(choices, target_accounts:, require_disposition: false)
    decisions = account_mappings.includes(:mappable).filter_map do |mapping|
      choice = choices[mapping.id]
      next if choice.nil?

      disposition, target_id = disposition_and_target(choice, legacy: !require_disposition)
      target = disposition == "link" ? target_accounts.find_by(id: target_id) : nil
      [ mapping, disposition, target ]
    end

    reject_undecided_accounts!(decisions)
    reject_unlinked_targets!(decisions)
    reject_duplicate_new_accounts!(decisions)

    transaction do
      decisions.each do |mapping, disposition, target|
        mapping.choices = {
          "include" => disposition != "ignore",
          "disposition" => disposition,
          "target" => TARGET_FLAGS[disposition]
        }
        mapping.mappable = target
        mapping.save!
      end
    end
  end

  # Nothing is decided on the person's behalf. A row the form did not answer is
  # reported by name, and the whole submission is refused until it is answered.
  def reject_undecided_accounts!(decisions)
    undecided = decisions.select { |_mapping, disposition, _target| disposition.nil? }
    return if undecided.empty?

    names = undecided.map { |mapping, _disposition, _target| mapping.account_name }
    rejected = undecided.first.first
    rejected.errors.add(:base, I18n.t(
      "money_money_import.errors.undecided",
      accounts: names.to_sentence,
      default: "Decide where these accounts go, or that they stay out: %{accounts}."
    ))
    raise ActiveRecord::RecordInvalid, rejected
  end

  # "Link to an existing account" without one is not a decision either: it would
  # quietly fall back to creating an account by name.
  def reject_unlinked_targets!(decisions)
    unlinked = decisions.select { |_mapping, disposition, target| disposition == "link" && target.nil? }
    return if unlinked.empty?

    names = unlinked.map { |mapping, _disposition, _target| mapping.account_name }
    rejected = unlinked.first.first
    rejected.errors.add(:base, I18n.t(
      "money_money_import.errors.unlinked_target",
      accounts: names.to_sentence,
      default: "Choose the account to link these ones to, or decide differently: %{accounts}."
    ))
    raise ActiveRecord::RecordInvalid, rejected
  end

  # Two accounts for one IBAN is the duplicate this wizard exists to prevent.
  # The person meant to link to the account that already owns it, so the
  # conflict is reported by name — and nothing is written until it is resolved.
  def reject_duplicate_new_accounts!(decisions)
    new_mappings = decisions.select { |_mapping, disposition, _target| disposition == "new" }.map(&:first)
    conflicting = new_account_conflicts(new_mappings)
    return if conflicting.empty?

    described = conflicting.map do |mapping, twin_name|
      I18n.t("money_money_import.errors.iban_conflict_row",
        account: mapping.account_name, name: twin_name, iban: mapping.iban,
        default: "%{account} would duplicate %{name} (IBAN %{iban})")
    end
    rejected = conflicting.first.first
    rejected.errors.add(:base, I18n.t("money_money_import.errors.iban_conflict",
      conflicts: described.to_sentence,
      default: "An account with this IBAN already exists: %{conflicts}. Link to it instead of creating a second account."))
    raise ActiveRecord::RecordInvalid, rejected
  end

  # [mapping, the name it would duplicate] for the rows chosen as "new": an IBAN
  # an account already owns, or another row of this import chosen for creation
  # with the same IBAN. Both are the duplicate this wizard exists to prevent.
  # `mappings` are the rows already chosen for creation.
  def new_account_conflicts(new_mappings)
    new_mappings.filter_map do |mapping|
      owners = mapping.iban_owners
      unless owners.empty?
        # A preselected target is a suggestion, not an exemption: choosing "new"
        # for an IBAN an account already owns is the duplicate itself.
        owner = owners.find { |candidate| candidate.id != mapping.mappable_id } || owners.first
        next [ mapping, owner.name ]
      end

      twin = new_mappings.find do |other|
        !other.equal?(mapping) && mapping.iban.present? && other.iban == mapping.iban
      end
      next [ mapping, twin.account_name ] if twin
    end
  end

  # MoneyMoney accounts the person pointed at an account the family already
  # has; the rest of the records create their own accounts.
  def account_targets
    ordered_account_mappings.each_with_object({}) do |mapping, targets|
      targets[mapping.key] = mapping.mappable if mapping.link? && mapping.mappable
    end
  end

  # Accounts the person explicitly wants as new accounts, even though one of
  # the same name exists.
  def new_account_source_ids
    ordered_account_mappings.select(&:explicit_new_account?).map(&:key)
  end

  # Accounts the person left out of the import entirely. Ignoring is possible
  # whether or not a match was found, and it always wins.
  def excluded_account_source_ids
    ordered_account_mappings.select(&:ignore?).map(&:key)
  end

  # Existing accounts this import writes into: the destinations the person linked.
  # They live on the MoneyMoney mapping rows, not on the generic import mappings,
  # so the publish-time write-access check cannot see them on its own. Accounts the
  # import created are excluded there (they are not pre-existing).
  def preexisting_target_account_ids
    account_mappings.where.not(mappable_id: nil).pluck(:mappable_id)
  end

  # What this import stamps on the rows it creates, so `Import#revert` can tell
  # them apart from the bank's rows it merely wrote into and matched.
  def created_entry_source
    ENTRY_SOURCE
  end

  # Accounts the family already has that this import will write into, so the
  # wizard and summary can say how many came from an IBAN proof rather than a
  # person picking a name out of a list.
  def accounts_matched_by_iban
    ordered_account_mappings.count do |mapping|
      mapping.link? && mapping.iban_target.present? && mapping.mappable_id == mapping.iban_target.id
    end
  end

  # Rows that would create a second account for an IBAN the family already
  # owns. Reportable outside the wizard, so a bad configuration is never only
  # visible in the form that produced it.
  def iban_conflicts
    ordered_account_mappings.filter_map do |mapping|
      owner = mapping.iban_conflict
      next if owner.nil?

      { "account" => mapping.account_name, "iban" => mapping.iban, "conflicts_with" => owner.name }
    end
  end

  def dry_run
    counts = record_counts
    { accounts: counts["Account"].to_i, categories: counts["Category"].to_i,
      transactions: counts["Transaction"].to_i, rules: counts["Rule"].to_i,
      budget_categories: counts["BudgetCategory"].to_i }
  end

  def import!
    return if data_committed?

    # The save step is not the only gate: two imports can both save a "new" row
    # for one IBAN before either publishes, and the first to publish makes the
    # second one a duplicate. The owner is re-read here, right before the accounts
    # are created.
    reject_duplicate_new_accounts!(
      ordered_account_mappings.map { |mapping| [ mapping, mapping.disposition, mapping.target ] }
    )

    transaction do
      imported = Family::DataImporter.new(
        family, raw_file_str,
        import: self,
        account_targets: account_targets,
        skip_account_source_ids: excluded_account_source_ids,
        create_new_account_source_ids: new_account_source_ids,
        match_existing: true,
        entry_source: ENTRY_SOURCE
      ).import!

      Account.where(id: imported[:account_ids]).update_all(import_id: id)
      # Only the rows this import created carry its id: a booking it merely
      # adopted belongs to whoever created it (a bank, or an earlier import), and
      # stamping it here made a later revert delete that other owner's row.
      # Adopted rows stay answerable through `matched_entry_ids` below.
      Entry.where(id: imported[:entry_ids]).update_all(import_id: id)
      remember_created_accounts!(imported[:account_ids_by_source])
      refresh_created_account_balances!(imported[:account_ids])
      matched_entry_ids = imported[:matched_entry_ids]
      update!(summary: summary.merge(
        "records" => imported[:summary],
        # What the importer could not decide; the wizard and the summary show it.
        "ambiguous_matches" => imported[:ambiguous_matches],
        # Where the accounts went, so "matched" and "skipped" are answerable
        # from the import record instead of only from the form the person saw.
        "accounts_matched_by_iban" => accounts_matched_by_iban,
        "accounts_created" => imported[:summary].dig("accounts", "created").to_i,
        "accounts_skipped" => excluded_account_source_ids.size,
        "iban_conflicts" => iban_conflicts,
        # Matched rows keep their own import_id (a revert must not delete a
        # provider's entry), so the import records which rows it wrote into.
        "matched_entry_ids" => matched_entry_ids.first(MATCHED_ENTRY_ID_LIMIT),
        "matched_entry_ids_truncated" => matched_entry_ids.size > MATCHED_ENTRY_ID_LIMIT
      ))
    end
  end

  # `accounts.balance` is a cache of the account's current value. The converter
  # writes the balance *before* the first booking, because that is what becomes
  # the opening anchor, and Sure then adds the entries on top — but only in the
  # history, never in the cache. Left alone, the cache keeps the opening figure
  # and every report that reads it (the balance sheet's "current") disagrees
  # with the same account's own history: a loan that owes 120 000 reads as 0.
  #
  # Only accounts this import created are refreshed: a provider-synced account
  # keeps the balance its bank reports, which is newer than anything a file says.
  def refresh_created_account_balances!(account_ids)
    Account.where(id: account_ids).find_each do |account|
      next if account.linked?

      # The anchor states the balance itself; the bookings move it the way Sure's
      # own history moves it, and there a positive amount on an asset is a
      # decrease. Summing the raw amounts turned a 50 € expense into a 50 € gain
      # (1 050 instead of 950) in the cache every report reads. A liability keeps
      # the raw sum: there a positive amount is debt.
      balance = account.entries.excluding_split_parents.sum do |entry|
        if entry.entryable_type == "Valuation" || account.classification != "asset"
          entry.amount
        else
          -entry.amount
        end
      end

      account.update!(balance: balance.to_d, cash_balance: balance.to_d)
    end
  end

  # The mapping is the account's identity across imports, but it only remembered
  # the targets a person *linked* to. An account this import created was
  # forgotten, so a second upload of the same file could not recognise it: for an
  # account without an IBAN there is nothing else to go by, and it was created
  # again (PayPal, Baudarlehen, Bausparvertrag, Amazon). Recording the account on
  # its mapping makes the next upload preselect it instead.
  def remember_created_accounts!(account_ids_by_source)
    return if account_ids_by_source.blank?

    account_ids_by_source.each do |source_id, account_id|
      mapping = account_mappings.find_by(key: source_id)
      next if mapping.nil? || mapping.mappable_id.present?

      mapping.update_columns(mappable_id: account_id, mappable_type: "Account", updated_at: Time.current)
    end
  end

  def record_counts
    counts = Hash.new(0)
    each_record { |record| counts[record["type"]] += 1 }
    counts
  end

  private
    # What the wizard submitted, in the order the disposition model reads it.
    # An older form still sends `include` plus a target select, which maps onto
    # the same three decisions.
    # What the person submitted for one row. A disposition is one of the three
    # explicit decisions; without one, the older form (include + destination
    # select) still decides when `legacy` is set, and otherwise the row counts as
    # undecided and is refused rather than turned into an implicit "create".
    def disposition_and_target(choice, legacy: true)
      # The include switch is the ignore control, and it is the one this wizard
      # has always had: off always wins and needs no disposition, so both the
      # current form and an older include-only submission express "leave it out".
      return [ "ignore", nil ] if choice[:include].to_s == "false" || choice[:include].to_s == "0"

      disposition = choice[:disposition].to_s
      if Import::MoneyMoneyAccountMapping::DISPOSITIONS.include?(disposition)
        return [ disposition, choice[:target_id].to_s ]
      end

      return [ nil, choice[:target_id].to_s ] unless legacy

      target_id = choice[:target_id].to_s
      [ target_id.empty? ? "new" : "link", target_id ]
    end

    def convert(io, password)
      raise ConversionError, "no passphrase given" if password.blank?

      with_database_file(io) do |path|
        source = MoneyMoneyImport::Source.new(path: path, password: password)
        converter = MoneyMoneyImport::Converter.new(source, family: family)
        [ converter.records, converter.summary ]
      end
    rescue MoneyMoneyImport::Source::WrongPassword
      raise ConversionError, I18n.t("money_money_import.errors.wrong_password",
        default: "The database could not be opened. Check the passphrase.")
    rescue MoneyMoneyImport::Source::Error => error
      raise ConversionError, error.message
    rescue MoneyMoneyImport::RuleParser::SyntaxError, MoneyMoneyImport::Converter::RuleError => error
      raise ConversionError, "A MoneyMoney rule could not be read: #{error.message}"
    end

    def with_database_file(io)
      file = Tempfile.new([ "money_money", ".sqlite" ])
      file.binmode
      file.chmod(0o600)

      IO.copy_stream(io, file)
      file.flush

      yield file.path
    ensure
      file&.close
      file&.unlink
    end

    def ndjson(records)
      records.map(&:to_json).join("\n")
    end

    def parsed_records
      raw_file_str.to_s.each_line.filter_map do |line|
        next if line.strip.empty?

        begin
          JSON.parse(line)
        rescue JSON::ParserError
          nil
        end
      end
    end

    def each_record
      raw_file_str.to_s.each_line do |line|
        next if line.strip.empty?

        begin
          yield JSON.parse(line)
        rescue JSON::ParserError
          next
        end
      end
    end
end
