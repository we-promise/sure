class TradeImport < Import
  # Labels read from the activity column. Dividend, Interest and Fee rows move
  # cash only, as Trade::CreateForm records income: no quantity or price, and
  # the amount column with the sign set by the label. Buy and Sell are
  # accepted, but the quantity's sign still decides those rows.
  AMOUNT_LABELS = { "dividend" => "Dividend", "interest" => "Interest", "fee" => "Fee" }.freeze
  ACCEPTED_LABELS = (AMOUNT_LABELS.keys + %w[buy sell]).freeze

  def self.amount_label_for(value)
    AMOUNT_LABELS[value.to_s.strip.downcase]
  end

  def import!
    transaction do
      mappings.each(&:create_mappable!)

      trades = rows.map do |row|
        mapped_account = if account
          account
        else
          mappings.accounts.mappable_for(row.account)
        end

        # Try to find or create security with ticker only
        security = find_or_create_security(
          ticker: row.ticker,
          exchange_operating_mic: row.exchange_operating_mic
        )

        amount_label = self.class.amount_label_for(row.entity_type)

        Trade.new(
          security: security,
          qty: amount_label ? 0 : row.qty,
          currency: row.currency.presence || mapped_account.currency,
          price: amount_label ? 0 : row.price,
          investment_activity_label: amount_label || investment_activity_label_for(row.qty),
          entry: Entry.new(
            account: mapped_account,
            date: row.date_iso,
            amount: amount_label ? labelled_amount(amount_label, row.amount) : row.signed_amount,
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

  def mapping_steps
    base = []
    base << Import::AccountMapping if account.nil?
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
    # Income is an inflow and a fee an outflow, whatever sign the file used.
    def labelled_amount(label, amount)
      amount.to_d.abs * (label == "Fee" ? 1 : -1)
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
