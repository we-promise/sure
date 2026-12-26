# Shared helpers for bank-statement CSV imports (Mediolanum, Revolut, …).
# Tolerates EU/US amounts, BOM, mixed separators, and preamble rows.
module Import::BankStatementCsv
  extend ActiveSupport::Concern

  include Import::PublishesTransactionRows

  COMPLETED_STATES = %w[COMPLETED COMPLETATO].to_set.freeze
  CURRENT_PRODUCTS = %w[Attuale Current].to_set.freeze

  included do
    # Remember an API/web-supplied separator before after_create defaults run.
    before_create :capture_explicit_col_sep
  end

  # EU/US amount strings, optional € / EUR / parentheses negatives / NBSP.
  def self.parse_bank_amount(raw)
    s = raw.to_s.strip.gsub(/[\s\u00a0\u202f]/, "").delete("€").gsub(/EUR/i, "")
    return nil if s.blank? || s == "-"

    negative = s.start_with?("-") || s.start_with?("(")
    cleaned = s.delete("()")

    number =
      if cleaned.include?(",") && cleaned.include?(".")
        if cleaned.rindex(",") > cleaned.rindex(".")
          cleaned.delete(".").tr(",", ".")
        else
          cleaned.delete(",")
        end
      elsif cleaned.include?(",")
        cleaned.delete(".").tr(",", ".")
      else
        cleaned
      end

    return nil unless number.match?(/\A-?\d+(?:\.\d+)?\z/)

    value = BigDecimal(number)
    negative ? -value.abs : value
  end

  # DD/MM/YYYY, ISO date, or datetime → YYYY-MM-DD.
  def self.parse_bank_date(raw)
    s = raw.to_s.strip
    return nil if s.blank?

    if (iso = s.match(/\A(\d{4})-(\d{2})-(\d{2})/))
      return "#{iso[1]}-#{iso[2]}-#{iso[3]}"
    end

    if (dmy = s.match(/\A(\d{1,2})[\/.\-](\d{1,2})[\/.\-](\d{4})/))
      return format("%04d-%02d-%02d", dmy[3].to_i, dmy[2].to_i, dmy[1].to_i)
    end

    nil
  end

  def self.detect_separator(header_line)
    line = header_line.to_s.delete_prefix("\uFEFF")
    semi = line.count(";")
    comma = line.count(",")
    semi > comma ? ";" : ","
  end

  def self.strip_bom(str)
    str.to_s.dup.force_encoding(Encoding::UTF_8).scrub.delete_prefix("\uFEFF")
  end

  # Single normalization shared by preflight header checks and row
  # generation, so both accept the same spellings (spaces/hyphens/*).
  def self.normalize_header(header)
    strip_bom(header.to_s).strip.downcase.gsub(/\*/, "").gsub(/[\s-]+/, "_")
  end

  class_methods do
    def parse_bank_amount(raw) = Import::BankStatementCsv.parse_bank_amount(raw)
    def parse_bank_date(raw) = Import::BankStatementCsv.parse_bank_date(raw)
    def detect_separator(header_line) = Import::BankStatementCsv.detect_separator(header_line)
    def strip_bom(str) = Import::BankStatementCsv.strip_bom(str)
  end

  # Called from Import#preset_for_uploaded_csv after raw_file_str is assigned.
  def preset_for_uploaded_csv
    return if raw_file_str.blank?
    # Keep an API/web-supplied separator; only autodetect when none was explicit.
    return if @explicit_col_sep.present?

    header_line = statement_header_line
    self.col_sep = self.class.detect_separator(header_line) if header_line.present?
  end

  # Remember a caller-supplied separator before defaults/preset (create + preflight).
  def lock_explicit_col_sep!(sep = col_sep)
    @explicit_col_sep = sep.to_s if sep.present?
  end

  # Public preflight entry: Import#parsed_csv is private; Mediolanum overrides it.
  def parsed_csv_for_preflight
    preset_for_uploaded_csv if raw_file_str.present?
    parsed_csv
  end

  # Optional aliases for API preflight header checks (date/amount/…).
  def header_aliases_for(_key)
    []
  end

  # Bank rows resolve their account through mapping unless one target
  # account was chosen, so destination-less imports are not publishable.
  def publishable?
    super && (account.present? || mappings.accounts.exists?)
  end

  def publishable_from_validation_stats?(invalid_rows_count:)
    super(invalid_rows_count: invalid_rows_count) && (account.present? || mappings.accounts.exists?)
  end

  private
    # Prefer the mapped account when the statement has no currency column.
    # Rows may still carry default_currency for Import::Row presence validation.
    def effective_row_currency(row, mapped_account)
      if statement_provides_currency? && row.currency.present?
        row.currency
      else
        mapped_account.currency.presence || family.currency
      end
    end

    def statement_provides_currency?
      false
    end

    def bank_amount(raw)
      Import::BankStatementCsv.parse_bank_amount(raw)
    end

    def bank_date(raw)
      Import::BankStatementCsv.parse_bank_date(raw)
    end

    def header_index(headers, *candidates)
      normalized = headers.map { |h| Import::BankStatementCsv.normalize_header(h) }
      candidates.each do |candidate|
        idx = normalized.index(Import::BankStatementCsv.normalize_header(candidate))
        return idx if idx
      end
      nil
    end

    def statement_header_line
      Import::BankStatementCsv.strip_bom(raw_file_str.to_s)
        .then { |s| Import.normalize_line_endings(s) }
        .each_line
        .map(&:strip)
        .find(&:present?)
    end

    def capture_explicit_col_sep
      @explicit_col_sep = col_sep if will_save_change_to_col_sep?
    end

    # Bank column defaults. Keep an explicitly supplied separator; otherwise
    # preset_for_uploaded_csv re-detects before parse.
    def assign_default_mappings
      assign_attributes(self.class.default_column_mappings)
      self.col_sep = @explicit_col_sep if @explicit_col_sep.present?
    end
end
