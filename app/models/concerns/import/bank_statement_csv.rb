# Shared helpers for bank-statement CSV imports (Mediolanum, Revolut, …).
# Tolerates EU/US amounts, BOM, mixed separators, and preamble rows.
module Import::BankStatementCsv
  extend ActiveSupport::Concern

  include Import::PublishesTransactionRows

  COMPLETED_STATES = %w[COMPLETED COMPLETATO].to_set.freeze
  CURRENT_PRODUCTS = %w[Attuale Current].to_set.freeze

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

  class_methods do
    def parse_bank_amount(raw) = Import::BankStatementCsv.parse_bank_amount(raw)
    def parse_bank_date(raw) = Import::BankStatementCsv.parse_bank_date(raw)
    def detect_separator(header_line) = Import::BankStatementCsv.detect_separator(header_line)
    def strip_bom(str) = Import::BankStatementCsv.strip_bom(str)
  end

  # Called from Import#preset_for_uploaded_csv after raw_file_str is assigned.
  def preset_for_uploaded_csv
    return if raw_file_str.blank?

    header_line = statement_header_line
    self.col_sep = self.class.detect_separator(header_line) if header_line.present?
  end

  private
    def bank_amount(raw)
      Import::BankStatementCsv.parse_bank_amount(raw)
    end

    def bank_date(raw)
      Import::BankStatementCsv.parse_bank_date(raw)
    end

    def header_index(headers, *candidates)
      normalized = headers.map { |h| Import::BankStatementCsv.strip_bom(h).strip.downcase }
      candidates.each do |candidate|
        idx = normalized.index(candidate.to_s.strip.downcase)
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
end

