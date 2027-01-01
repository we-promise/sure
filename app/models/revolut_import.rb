class RevolutImport < Import
  include Import::BankStatementCsv

  after_create :set_mappings

  DATE_HEADERS = [ "Completed Date", "Date completed", "Data di completamento", "Date" ].freeze
  DESC_HEADERS = [ "Description", "Descrizione", "Reference" ].freeze
  AMOUNT_HEADERS = [ "Amount", "Importo" ].freeze
  FEE_HEADERS = [ "Fee", "Costo" ].freeze
  STATE_HEADERS = [ "State", "Status", "Stato" ].freeze
  TYPE_HEADERS = [ "Type", "Tipo" ].freeze
  PRODUCT_HEADERS = [ "Product", "Prodotto" ].freeze

  DEFAULT_COLUMN_MAPPINGS = {
    signage_convention: "inflows_positive",
    date_format: "%Y-%m-%d",
    number_format: "1,234.56",
    col_sep: ",",
    date_col_label: "Data di completamento",
    name_col_label: "Descrizione",
    category_col_label: "Tipo",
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
    i_amount = header_index(headers, *AMOUNT_HEADERS)
    i_fee = header_index(headers, *FEE_HEADERS)
    i_state = header_index(headers, *STATE_HEADERS)
    i_type = header_index(headers, *TYPE_HEADERS)
    i_product = header_index(headers, *PRODUCT_HEADERS)

    if i_date.nil? || i_desc.nil? || i_amount.nil?
      errors.add(:base, I18n.t("imports.errors.revolut_unrecognized"))
      raise ActiveRecord::RecordInvalid, self
    end

    mapped_rows = []
    csv_rows.each.with_index(1) do |row, index|
      if i_state
        state = row[i_state].to_s.strip.upcase
        next if state.present? && !COMPLETED_STATES.include?(state)
      end

      raw_date = row[i_date].to_s.strip
      raw_amount = row[i_amount].to_s.strip
      date = bank_date(raw_date)
      amount = bank_amount(raw_amount)
      # Revolut Fee/Costo is excluded from Amount; fold it into the cash impact.
      raw_fee = i_fee ? row[i_fee].to_s.strip : ""
      fee = bank_amount(raw_fee)
      amount -= fee.abs if amount && fee&.positive?
      # A nonblank fee that fails to parse must stay visible for Clean
      # validation instead of being silently dropped (see stored_amount below).
      malformed_fee = raw_fee.present? && fee.nil?
      raw_desc = row[i_desc].to_s.strip
      raw_desc = row[i_type].to_s.strip if raw_desc.blank? && i_type
      raw_desc = "Revolut" if raw_desc.blank?

      next if amount&.zero?
      # Skip blank money rows; keep unparseable date/amount for Clean validation.
      next if raw_date.blank? && raw_amount.blank?

      product = i_product ? row[i_product].to_s.strip : ""
      tipo = i_type ? row[i_type].to_s.strip : ""
      description = product.present? && !CURRENT_PRODUCTS.include?(product) ? "#{raw_desc} · #{product}" : raw_desc

      stored_amount = amount ? amount.to_s("F") : raw_amount
      stored_amount = "#{raw_amount} (Fee: #{raw_fee})" if malformed_fee && amount

      mapped_rows << {
        source_row_number: index,
        date: date.presence || raw_date,
        amount: stored_amount,
        currency: default_currency.to_s,
        name: description,
        category: tipo.presence || product,
        notes: raw_desc,
        account: product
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
    keys = %i[date amount name currency category notes]
    keys.unshift(:account) if account.nil?
    keys
  end

  def header_aliases_for(key)
    case key
    when :date then DATE_HEADERS
    when :amount then AMOUNT_HEADERS
    when :name then DESC_HEADERS
    else []
    end
  end

  def csv_template
    template = <<~CSV
      Tipo,Prodotto,Data di inizio,Data di completamento,Descrizione,Importo,Costo,Valuta,State,Saldo
      Ricarica,Attuale,2026-08-01 09:00:00,2026-08-01 09:00:01,Pagamento da TEST USER,500,0,EUR,COMPLETATO,500
      Pagamento,Attuale,2026-08-02 12:00:00,2026-08-02 12:00:00,Esselunga,-45.20,0,EUR,COMPLETATO,254.80
    CSV

    CSV.parse(template, headers: true)
  end

  private
    def set_mappings
      assign_default_mappings
      save!
    end

    # The statement's Currency column is not used: publish always takes the
    # mapped account's currency, falling back to the family's.
    def effective_row_currency(_row, mapped_account)
      mapped_account.currency.presence || family.currency
    end
end
