class PlaidAccount::Investments::HoldingsSnapshot
  Unreconciled = Class.new(StandardError)
  Component = Data.define(:security_id, :quantity, :price, :amount)
  Position = Data.define(:security, :quantity, :price, :amount)

  def initialize(plaid_account, security_resolver:)
    @plaid_account = plaid_account
    @security_resolver = security_resolver
    @currency = plaid_account.currency
    @rows = plaid_account.raw_holdings_payload&.dig("holdings") || []
  end

  # Ordinary snapshots continue to support holdings with different price dates
  # and cash inferred from the account balance. Apply the stricter check when
  # Plaid would write more than one row to the same security and currency.
  def split_positions?
    keys = @rows.map { |row| [ row["security_id"], row_currency(row) ] }
    keys.size != keys.uniq.size
  end

  def single_cash_row?
    @rows.one? && @security_resolver.brokerage_cash_id?(@rows.first["security_id"])
  end

  def position_count
    @rows.count { |row| !@security_resolver.brokerage_cash_id?(row["security_id"]) }
  end

  def positions
    normalize!
    @positions
  end

  def cash_balance
    normalize!
    @cash_balance
  end

  private
    def normalize!
      return if defined?(@positions)

      fail_snapshot!("missing_holdings") if @rows.empty?
      fail_snapshot!("changed_account_total") if @plaid_account.raw_holdings_payload["_balance_changed"]
      multiplier = Money::Currency.new(@currency).minor_unit_conversion
      # An available balance can be just the spendable cash. It cannot
      # establish that every security in a split snapshot was received.
      total = decimal(@plaid_account.current_balance)
      fail_snapshot!("account_balance") unless total
      components = @rows.map { |row| component(row, multiplier) }

      # Identical rows can be legitimate. Only discard exact raw repeats if
      # counting every row fails and the deduplicated result matches the total.
      unless reconciles?(components, total, multiplier)
        distinct = @rows.zip(components).uniq(&:first).map(&:last)
        fail_snapshot!("account_total_mismatch") unless reconciles?(distinct, total, multiplier)
        components = distinct
      end

      positions = []
      cash = 0.to_d
      components.group_by(&:security_id).each do |id, group|
        prices = group.map(&:price).uniq
        fail_snapshot!("inconsistent_prices") unless prices.one?

        amount = group.sum(&:amount)
        resolved = @security_resolver.resolve(plaid_security_id: id)
        if resolved.brokerage_cash?
          # The resolver recognizes CUR:USD, even on rows missing an ISO code.
          fail_snapshot!("mixed_currencies") unless @currency == "USD"
          cash += amount
        elsif resolved.security
          positions << Position.new(security: resolved.security, quantity: group.sum(&:quantity), price: prices.first, amount: amount)
        else
          fail_snapshot!("unresolved_security")
        end
      end

      fail_snapshot!("ambiguous_security") unless positions.map(&:security).uniq.size == positions.size

      # Provider precision can exceed the database precision. Rounding each
      # stored position separately must not change the reconciled total.
      stored = positions.sum { |position| position.amount.round(Holding.columns_hash.fetch("amount").scale) }
      stored += cash.round(Account.columns_hash.fetch("cash_balance").scale)
      fail_snapshot!("storage_precision") unless (stored * multiplier).round == (total * multiplier).round

      @positions = positions
      @cash_balance = cash
    rescue Money::Currency::UnknownCurrencyError
      fail_snapshot!("unsupported_currency")
    end

    def component(row, multiplier)
      if row_currency(row) != @currency || (row["iso_currency_code"].blank? && row["unofficial_currency_code"].present?)
        fail_snapshot!("mixed_currencies")
      end
      id = row["security_id"]
      quantity = decimal(row["quantity"])
      price = decimal(row["institution_price"])
      fail_snapshot!("invalid_holding") unless id.present? && quantity && !quantity.negative? && price&.positive?

      computed = quantity * price
      value = row["institution_value"]
      amount = value.nil? ? computed : decimal(value)
      unless amount && !amount.negative? && (quantity.nonzero? || amount.zero?) && ((amount - computed) * multiplier).abs <= 1
        fail_snapshot!("invalid_institution_value")
      end

      Component.new(security_id: id, quantity: quantity, price: price, amount: amount)
    end

    def reconciles?(components, total, multiplier)
      (components.sum(&:amount) * multiplier).round == (total * multiplier).round
    end

    def row_currency(row)
      row["iso_currency_code"].presence || @currency
    end

    def decimal(value)
      parsed = BigDecimal(value.to_s, exception: false)
      parsed if parsed&.finite?
    end

    def fail_snapshot!(reason)
      raise Unreconciled, reason
    end
end
