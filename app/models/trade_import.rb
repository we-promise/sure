class TradeImport < Import
  # Labels read from the activity column. Dividend, Interest and Fee rows move
  # cash only, as Trade::CreateForm records income: no quantity or price, and
  # the amount column with the sign set by the label. Buy and Sell set the
  # trade's direction. A row without a label keeps the quantity's sign.
  AMOUNT_LABELS = Trade::CreateForm::CASH_TRADE_LABELS
  DIRECTION_LABELS = Trade::CreateForm::SECURITY_TRADE_LABELS.slice("buy", "sell").freeze
  ACCEPTED_LABELS = (AMOUNT_LABELS.keys + DIRECTION_LABELS.keys).freeze

  def self.amount_label_for(value)
    AMOUNT_LABELS[value.to_s.strip.downcase]
  end

  def import!
    transaction do
      # Every mapping is loaded once, with what it maps to, and reused below:
      # per-mapping or per-row lookups would grow with the import (which can
      # carry thousands of rows) inside this transaction.
      all_mappings = mappings.includes(:mappable).to_a
      all_mappings.each(&:create_mappable!)

      security_mappings = all_mappings.grep(Import::SecurityMapping)
      ensure_securities_mapped!(security_mappings)
      security_mappings.each(&:bring_selection_online!)

      securities_by_key = security_mappings.index_by(&:key)
      accounts_by_key = all_mappings.grep(Import::AccountMapping).index_by(&:key)

      trades = rows.map do |row|
        mapped_account = account || accounts_by_key[row.account]&.mappable

        # Prefer the security from this row's (ticker, MIC) mapping; fall back
        # to direct resolution so auto-matched/edge rows (and the API flow,
        # which adds no mapping step) still resolve.
        mapping_key = Import::SecurityMapping.key_for(
          ticker: row.ticker,
          exchange_operating_mic: row.exchange_operating_mic
        )
        security = securities_by_key[mapping_key]&.mappable ||
          find_or_create_security(
            ticker: row.ticker,
            exchange_operating_mic: row.exchange_operating_mic
          )

        values = trade_values_for(row)

        Trade.new(
          security: security,
          qty: values[:qty],
          currency: row.currency.presence || mapped_account.currency,
          price: values[:price],
          investment_activity_label: values[:label],
          entry: Entry.new(
            account: mapped_account,
            date: row.date_iso,
            amount: values[:amount],
            name: row.name,
            currency: row.currency.presence || mapped_account.currency,
            import: self,
            import_locked: true  # Protect from provider sync overwrites
          ),
        )
      end

      Trade.import!(trades, recursive: true)
    end
  end

  # Memoized for the life of this object, so the security mapping step counts
  # the rows once however many mappings it renders. Its mappings must share
  # this object, so the step loads them through the mappings association.
  def security_row_counts
    @security_row_counts ||= Import::SecurityMapping.row_counts_by_key(self)
  end

  def mapping_steps
    base = []
    base << Import::AccountMapping if account.nil?
    base << Import::SecurityMapping
    base
  end

  def required_column_keys
    %i[date ticker qty price]
  end

  def column_keys
    base = %i[date ticker exchange_operating_mic currency qty price amount entity_type name]
    base.unshift(:account) if account.nil?
    base
  end

  def dry_run
    mappings = { transactions: rows_count }

    mappings.merge(
      accounts: Import::AccountMapping.for_import(self).creational.count
    ) if account.nil?

    mappings
  end

  def csv_template
    template = <<~CSV
      date*,ticker*,exchange_operating_mic,currency,qty*,price*,account,name,amount,type
      2024-05-15,AAPL,XNAS,USD,10,150.00,Trading Account,Apple Inc. Purchase,,Buy
      2024-05-16,GOOGL,XNAS,USD,-5,2500.00,Investment Account,Alphabet Inc. Sale,,Sell
      2024-05-17,TSLA,XNAS,USD,2,700.50,Retirement Account,Tesla Inc. Purchase,,Buy
      2024-05-20,AAPL,XNAS,USD,0,0,Trading Account,Apple Inc. Dividend,12.34,Dividend
    CSV

    csv = CSV.parse(template, headers: true)
    csv.delete("account") if account.present?
    csv
  end

  private
    # Publishing uses only what the mapping step left. If a security mapping
    # was cleared or broken after the import was queued, the import fails
    # rather than treating the CSV label as a ticker.
    def ensure_securities_mapped!(security_mappings)
      unmapped = security_mappings.reject(&:publishable?)
      return if unmapped.empty?

      message = I18n.t("imports.errors.unmapped_securities", keys: unmapped.map(&:display_key).to_sentence)
      errors.add(:base, message)
      raise Import::MappingError, message
    end

    # Amount and activity come only from their mapped columns: a running
    # balance or a security "type" column would otherwise be read as a value.
    def csv_fallback_headers(field, *headers)
      field.in?(%i[amount entity_type]) ? [] : super
    end

    def trade_values_for(row)
      activity = row.entity_type.to_s.strip.downcase

      if (label = AMOUNT_LABELS[activity])
        # Income is an inflow and a fee an outflow, whatever sign the file used.
        { qty: 0, price: 0, label: label, amount: row.amount.to_d.abs * (label == "Fee" ? 1 : -1) }
      elsif (label = DIRECTION_LABELS[activity])
        qty = row.qty.to_d.abs * (label == "Sell" ? -1 : 1)
        { qty: qty, price: row.price, label: label, amount: row.price.to_d * qty }
      else
        { qty: row.qty, price: row.price, label: investment_activity_label_for(row.qty), amount: row.signed_amount }
      end
    end

    def investment_activity_label_for(qty)
      # Set activity label based on quantity signage
      # Buy trades have positive qty, Sell trades have negative qty
      return nil if qty.blank? || qty.to_d.zero?
      qty.to_d.positive? ? "Buy" : "Sell"
    end

    def find_or_create_security(ticker: nil, exchange_operating_mic: nil)
      return nil unless ticker.present?

      # Avoids resolving the same security over and over again (resolver potentially makes network calls)
      @security_cache ||= {}

      cache_key = [ ticker, exchange_operating_mic ].compact.join(":")

      security = @security_cache[cache_key]

      return security if security.present?

      security = Security::Resolver.new(
        ticker,
        exchange_operating_mic: exchange_operating_mic.presence
      ).resolve

      @security_cache[cache_key] = security

      security
    end
end
