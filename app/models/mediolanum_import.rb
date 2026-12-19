class MediolanumImport < Import
  include Import::BankStatementCsv

  after_create :set_mappings

  DATE_HEADERS = [
    "Operazione", "Data", "Data contabile", "Data valuta", "Date", "Booking Date"
  ].freeze
  DESC_HEADERS = [
    "Descrizione", "Descrizione movimento", "Causale", "Description", "Notes"
  ].freeze
  TYPE_HEADERS = [ "Tipologia Operazione", "Tipologia", "Type" ].freeze
  AMOUNT_HEADERS = [ "Importo", "Amount", "Importo (€)", "Importo EUR" ].freeze
  CREDIT_HEADERS = [ "Entrate", "Avere", "Credit" ].freeze
  DEBIT_HEADERS = [ "Uscite", "Dare", "Debit" ].freeze
  MONEY_HEADERS = (AMOUNT_HEADERS + CREDIT_HEADERS + DEBIT_HEADERS).freeze

  DEFAULT_COLUMN_MAPPINGS = {
    signage_convention: "inflows_positive",
    date_format: "%Y-%m-%d",
    number_format: "1,234.56",
    col_sep: ";",
    date_col_label: "Operazione",
    name_col_label: "Descrizione",
    category_col_label: "Tipologia Operazione",
    notes_col_label: "Descrizione"
  }.freeze

  def self.default_column_mappings
    DEFAULT_COLUMN_MAPPINGS
  end

  def generate_rows_from_csv
    rows.destroy_all

    headers = csv_rows.headers
    i_date = header_index(headers, *DATE_HEADERS)
    i_desc = header_index(headers, *DESC_HEADERS)
    i_tipo = header_index(headers, *TYPE_HEADERS)
    i_amount = header_index(headers, *AMOUNT_HEADERS)
    i_entrate = header_index(headers, *CREDIT_HEADERS)
    i_uscite = header_index(headers, *DEBIT_HEADERS)

    if i_date.nil? || i_desc.nil? || (i_amount.nil? && i_entrate.nil? && i_uscite.nil?)
      errors.add(:base, I18n.t("imports.errors.mediolanum_unrecognized"))
      raise ActiveRecord::RecordInvalid, self
    end

    mapped_rows = []
    csv_rows.each.with_index(1) do |row, index|
      raw_date = row[i_date].to_s.strip
      raw_desc = row[i_desc].to_s.strip
      next if raw_desc.blank?

      date = bank_date(raw_date)
      amount, raw_amount = mediolanum_amount_for(row, i_amount, i_entrate, i_uscite)
      next if amount&.zero?
      next if amount.nil? && raw_amount.blank?

      mapped_rows << {
        source_row_number: index,
        date: date.presence || raw_date,
        amount: amount ? amount.to_s("F") : raw_amount,
        # Statement has no currency column; publish prefers the mapped account.
        currency: family.currency.to_s,
        name: clean_description(raw_desc),
        category: i_tipo ? row[i_tipo].to_s.strip : "",
        notes: raw_desc,
        account: ""
      }
    end

    rows.insert_all!(mapped_rows) if mapped_rows.any?
    update_column(:rows_count, rows.count)
  end

  def import!
    publish_transaction_rows!(preserve_existing_metadata: true)
  end

  def mapping_steps
    steps = [ Import::CategoryMapping ]
    steps << Import::AccountMapping if account.nil?
    steps
  end

  def required_column_keys
    %i[date amount name]
  end

  def column_keys
    keys = %i[date amount name category notes]
    keys.unshift(:account) if account.nil?
    keys
  end

  def header_aliases_for(key)
    case key
    when :date then DATE_HEADERS
    when :amount then MONEY_HEADERS
    when :name then DESC_HEADERS
    else []
    end
  end

  def csv_template
    template = <<~CSV
      Operazione;Valuta;Tipologia Operazione;Descrizione;Uscite;Entrate
      31/07/2026;31/07/2026;Bonifici;BONIFICO - SEPA ISTANTANEO A VS FAVORE TEST;;400.00 €
      31/07/2026;31/07/2026;Mutui - Prestiti;PAG. MUTUO/FIN. VARI NUM. 740/00136196;-109.60 €;
    CSV

    CSV.parse(template, headers: true, col_sep: ";")
  end

  # Skip bank preamble (IBAN/saldi) so CSV.parse sees the real header row.
  def parsed_csv
    return @parsed_csv if defined?(@parsed_csv)

    content, sep = strip_to_header(raw_file_str || "")
    self.col_sep = sep if sep.present? && col_sep != sep
    @parsed_csv = self.class.parse_csv_str(content, col_sep: col_sep)
  end

  private
    def set_mappings
      assign_default_mappings
      save!
    end

    def statement_header_line
      content, = strip_to_header(raw_file_str || "")
      content.each_line.find { |line| line.strip.present? }
    end

    def strip_to_header(csv_str)
      lines = Import.normalize_line_endings(self.class.strip_bom(csv_str)).lines
      idx = nil
      sep = col_sep.presence || ";"

      [ sep, ";", "," ].uniq.each do |candidate|
        idx = lines.find_index { |line| mediolanum_header_line?(line, candidate) }
        if idx
          sep = candidate
          break
        end
      end

      return [ csv_str, sep ] if idx.nil?

      [ lines[idx..].join, sep ]
    end

    def mediolanum_header_line?(line, separator)
      cells = CSV.parse_line(line, col_sep: separator, liberal_parsing: true).to_a
      return false if cells.blank?

      has_desc = header_index(cells, *DESC_HEADERS)
      has_date = header_index(cells, *DATE_HEADERS)
      has_money = header_index(cells, *MONEY_HEADERS)
      has_desc && has_date && has_money
    rescue CSV::MalformedCSVError
      false
    end

    def mediolanum_amount_for(row, i_amount, i_entrate, i_uscite)
      if i_amount
        raw = row[i_amount].to_s.strip
        [ bank_amount(raw), raw ]
      else
        credit_raw = i_entrate ? row[i_entrate].to_s.strip : ""
        debit_raw = i_uscite ? row[i_uscite].to_s.strip : ""
        credit = i_entrate ? bank_amount(credit_raw) : nil
        debit = i_uscite ? bank_amount(debit_raw) : nil

        if credit && !credit.zero?
          [ credit.abs, credit_raw ]
        elsif debit && !debit.zero?
          [ -debit.abs, debit_raw ]
        else
          # Prefer an unparseable nonblank cell for Clean; skip true zeros.
          malformed = [ debit_raw, credit_raw ].find { |raw| raw.present? && bank_amount(raw).nil? }
          [ nil, malformed.to_s ]
        end
      end
    end

    # Mediolanum card causali are long; keep a short merchant label for the entry name.
    def clean_description(raw)
      if (co = raw.match(/C\/O\s+(.+?)\s+CARTA N\./i))
        return co[1].gsub(/\s+/, " ").strip
      end
      return "SKY" if raw.match?(/\bSKY\b[\s\S]*?ABBONATO\s+\d+/i)
      return "Satispay" if /SATISPAY/i.match?(raw) && /ADDEBITO DIRETTO/i.match?(raw)
      return "Fastweb" if /FASTWEB/i.match?(raw)
      return "Bonifico Pocket Revolut" if /POCKET REVOLUT|REVOITM/i.match?(raw)
      return "Ricarica carta prepagata" if /RICARICA\/RIMBORSO CARTA.*PREPAGAT/i.match?(raw)
      return "Commissione ricarica prepagata" if /COMMISSIONE EMISSIONE\/RICARICA CARTA.*PREPAGAT/i.match?(raw)

      compact = raw.gsub(/\s+/, " ").strip
      compact.length > 100 ? "#{compact[0, 100]}…" : compact
    end
end
