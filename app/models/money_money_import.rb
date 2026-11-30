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

  # Nothing has been imported until the upload has been converted.
  def publishable?
    raw_file_str.present?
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
        mapping.choices = { "name" => data["name"] }
        mapping.mappable ||= Import::MoneyMoneyAccountMapping.previous_target_for(self, data["id"])
        mapping.save!
      end
    end
  end

  # Saves the person's choices, keyed by mapping ID: include the account or
  # leave it out, and the account whose bookings it takes over.
  def apply_account_choices!(choices, target_accounts:)
    transaction do
      account_mappings.includes(:mappable).each do |mapping|
        choice = choices[mapping.id]
        next if choice.nil?

        target_id = choice[:target_id].to_s
        mapping.choices = {
          "include" => choice[:include] == "1",
          # Remembered explicitly: "no target" chosen here means "create a new
          # account", which must not silently become an existing one by name.
          "target" => target_id.empty? ? "new" : "existing"
        }
        mapping.mappable = target_id.empty? ? nil : target_accounts.find_by(id: target_id)
        mapping.save!
      end
    end
  end

  # MoneyMoney accounts the person pointed at an account the family already
  # has; the rest of the records create their own accounts.
  def account_targets
    account_mappings.includes(:mappable).each_with_object({}) do |mapping, targets|
      targets[mapping.key] = mapping.mappable if mapping.include? && mapping.mappable
    end
  end

  # Accounts the person explicitly wants as new accounts, even though one of
  # the same name exists.
  def new_account_source_ids
    account_mappings.select { |mapping| mapping.include? && mapping.explicit_new_account? }.map(&:key)
  end

  def excluded_account_source_ids
    account_mappings.reject(&:include?).map(&:key)
  end

  def dry_run
    counts = record_counts
    { accounts: counts["Account"].to_i, categories: counts["Category"].to_i,
      transactions: counts["Transaction"].to_i, rules: counts["Rule"].to_i,
      budget_categories: counts["BudgetCategory"].to_i }
  end

  def import!
    return if data_committed?

    transaction do
      imported = Family::DataImporter.new(
        family, raw_file_str,
        import: self,
        account_targets: account_targets,
        skip_account_source_ids: excluded_account_source_ids,
        create_new_account_source_ids: new_account_source_ids,
        match_existing: true
      ).import!

      Account.where(id: imported[:account_ids]).update_all(import_id: id)
      Entry.where(id: imported[:entry_ids]).update_all(import_id: id)
      update!(summary: summary.merge(
        "records" => imported[:summary],
        # What the importer could not decide; the wizard and the summary show it.
        "ambiguous_matches" => imported[:ambiguous_matches]
      ))
    end
  end

  def record_counts
    counts = Hash.new(0)
    each_record { |record| counts[record["type"]] += 1 }
    counts
  end

  private
    def convert(io, password)
      raise ConversionError, "no passphrase given" if password.blank?

      with_database_file(io) do |path|
        source = MoneyMoneyImport::Source.new(path: path, password: password)
        converter = MoneyMoneyImport::Converter.new(source)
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

    # sqlcipher needs a path, so the upload is spooled to a private temp file
    # that is removed even when conversion raises.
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
