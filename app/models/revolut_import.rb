class RevolutImport < Import
  include Import::BankStatementCsv

  after_create :set_mappings

  DEFAULT_COLUMN_MAPPINGS = {
    signage_convention: "inflows_positive",
    date_format: "%Y-%m-%d",
    number_format: "1,234.56",
    col_sep: ",",
    date_col_label: "Data di completamento",
    name_col_label: "Descrizione",
    category_col_label: "Tipo",
    currency_col_label: "Valuta",
    notes_col_label: "Descrizione"
  }.freeze

  def self.default_column_mappings
    DEFAULT_COLUMN_MAPPINGS
  end

  def generate_rows_from_csv
    rows.destroy_all

    headers = csv_rows.headers
    i_date = header_index(headers, "Completed Date", "Date completed", "Data di completamento", "Date")
    i_desc = header_index(headers, "Description", "Descrizione", "Reference")
    i_amount = header_index(headers, "Amount", "Importo")
    i_state = header_index(headers, "State", "Status", "Stato")
    i_currency = header_index(headers, "Currency", "Valuta")
    i_type = header_index(headers, "Type", "Tipo")
    i_product = header_index(headers, "Product", "Prodotto")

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

      date = bank_date(row[i_date])
      amount = bank_amount(row[i_amount])
      raw_desc = row[i_desc].to_s.strip
      raw_desc = row[i_type].to_s.strip if raw_desc.blank? && i_type
      raw_desc = "Revolut" if raw_desc.blank?
      next if date.blank? || amount.nil? || amount.zero?

      product = i_product ? row[i_product].to_s.strip : ""
      tipo = i_type ? row[i_type].to_s.strip : ""
      description = product.present? && !CURRENT_PRODUCTS.include?(product) ? "#{raw_desc} · #{product}" : raw_desc
      currency = (i_currency ? row[i_currency].to_s.strip : nil).presence || default_currency.to_s

      mapped_rows << {
        source_row_number: index,
        date: date,
        amount: amount.to_s("F"),
        currency: currency,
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
    publish_transaction_rows!
  end

  def mapping_steps
    steps = [ Import::CategoryMapping ]
    steps << Import::AccountMapping if account.nil?
    steps
  end

  def required_column_keys
    %i[date amount]
  end

  def column_keys
    keys = %i[date amount name currency category notes]
    keys.unshift(:account) if account.nil?
    keys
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
      assign_attributes(self.class.default_column_mappings)
      save!
    end
end
