class Trading212Account::ActivitiesProcessor
  include Trading212Account::DataHelpers

  # T212 transaction types that map to cash flows
  DEPOSIT_TYPE = "DEPOSIT".freeze
  WITHDRAW_TYPE = "WITHDRAW".freeze
  INTEREST_TYPES = %w[INTEREST INTEREST_ON_FREE_CASH LENDING_INTEREST].freeze
  FEE_TYPE = "FEE".freeze

  def initialize(trading212_account)
    @trading212_account = trading212_account
  end

  def process
    return { trades: 0, dividends: 0, transactions: 0 } unless account.present?

    trade_count = Array(@trading212_account.raw_orders_payload).sum do |order|
      process_order(order.with_indifferent_access) ? 1 : 0
    end

    dividend_count = Array(@trading212_account.raw_dividends_payload).sum do |dividend|
      process_dividend(dividend.with_indifferent_access) ? 1 : 0
    end

    transaction_count = Array(@trading212_account.raw_transactions_payload).sum do |transaction|
      process_cash_transaction(transaction.with_indifferent_access) ? 1 : 0
    end

    { trades: trade_count, dividends: dividend_count, transactions: transaction_count }
  end

  private

    def account
      @trading212_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def currency
      @trading212_account.currency
    end

    def process_order(raw)
      # T212 orders response is {order: {...}, fill: {...}}
      order = (raw[:order] || {}).with_indifferent_access
      fill  = (raw[:fill]  || {}).with_indifferent_access

      return false unless order[:status].to_s.upcase == "FILLED"

      instrument = (order[:instrument] || {}).with_indifferent_access
      t212_ticker = instrument[:ticker].presence || order[:ticker].to_s
      return false if t212_ticker.blank?

      quantity        = parse_decimal(fill[:quantity])
      filled_quantity = quantity&.abs
      fill_price      = parse_decimal(fill[:price])

      return false unless filled_quantity && fill_price
      return false if filled_quantity.zero?

      isin     = instrument[:isin].presence
      ticker   = standard_ticker(t212_ticker)
      name     = instrument[:name].presence || ticker
      security = resolve_security_direct(isin, ticker, name)
      return false unless security

      transfer        = fill[:type].to_s.upcase == "FOP"
      is_buy          = transfer ? quantity.positive? : order[:side].to_s.upcase == "BUY"
      activity_label  = transfer ? Trade::TRANSFER_LABEL : (is_buy ? "Buy" : "Sell")
      signed_quantity = is_buy ? filled_quantity : -filled_quantity
      instrument_ccy, fill_price = normalize_minor_units(instrument[:currency].presence || currency, fill_price)

      if transfer
        # An in-specie transfer's wallet value is a valuation. Only the shares move.
        amount, exchange_rate = 0, nil
      else
        amount, exchange_rate = trade_amount_and_rate(order, fill, instrument_ccy, fill_price * filled_quantity)
        amount = is_buy ? amount : -amount
      end

      date           = parse_date(fill[:filledAt] || order[:createdAt]) || Date.current
      order_id       = (fill[:id] || order[:id]).to_s
      external_id    = "trading212_order_#{order_id}"

      import_adapter.import_trade(
        external_id:    external_id,
        security:       security,
        quantity:       signed_quantity,
        price:          fill_price,
        amount:         amount,
        currency:       instrument_ccy,
        date:           date,
        name:           build_order_name(security.ticker, signed_quantity, transfer: transfer),
        source:         "trading212",
        activity_label: activity_label,
        cashless_transfer: transfer,
        exchange_rate:  exchange_rate,
        clear_exchange_rate: transfer
      )

      true
    rescue => e
      DebugLogEntry.capture(
        category: "sync",
        level: "error",
        message: "Trading212Account::ActivitiesProcessor - Failed to process order #{raw.dig(:order, :id)}: #{e.message}",
        source: "trading212",
        family: @trading212_account.trading212_item.family,
        provider_key: "trading212",
        metadata: { order_id: raw.dig(:order, :id), trading212_account_id: @trading212_account.id }
      )
      false
    end

    def process_dividend(dividend)
      reference = dividend[:reference].to_s
      return false if reference.blank?

      amount = parse_decimal(dividend[:amount])
      return false unless amount && amount > 0

      t212_ticker = dividend[:ticker].to_s
      security = t212_ticker.present? ? resolve_security_for_ticker(t212_ticker) : nil

      date = parse_date(dividend[:paidOn]) || Date.current


      import_adapter.import_transaction(
        external_id: "trading212_dividend_#{reference}",
        amount: -amount.abs,
        currency: dividend[:currency].presence || currency,
        date: date,
        name: build_dividend_name(security),
        source: "trading212",
        investment_activity_label: "Dividend",
        extra: {
          security_id: security&.id,
          trading212: {
            reference: reference,
            ticker: t212_ticker,
            quantity: dividend[:quantity],
            gross_amount_per_share: dividend[:grossAmountPerShare],
            type: dividend[:type]
          }.compact
        }
      )

      true
    rescue => e
      DebugLogEntry.capture(
        category: "sync",
        level: "error",
        message: "Trading212Account::ActivitiesProcessor - Failed to process dividend #{dividend[:reference]}: #{e.message}",
        source: "trading212",
        family: @trading212_account.trading212_item.family,
        provider_key: "trading212",
        metadata: { reference: dividend[:reference], trading212_account_id: @trading212_account.id }
      )
      false
    end

    def process_cash_transaction(transaction)
      reference = transaction[:reference].to_s
      return false if reference.blank?

      type = transaction[:type].to_s.upcase
      amount = parse_decimal(transaction[:amount])
      return false unless amount && !amount.zero?

      label, signed_amount = classify_transaction(type, amount)
      return false unless label

      date = parse_date(transaction[:dateTime]) || Date.current

      import_adapter.import_transaction(
        external_id: "trading212_transaction_#{reference}",
        amount: signed_amount,
        currency: transaction[:currency].presence || currency,
        date: date,
        name: label,
        source: "trading212",
        investment_activity_label: label,
        extra: {
          trading212: {
            reference: reference,
            type: type,
            amount: transaction[:amount],
            currency: transaction[:currency]
          }.compact
        },
        replace_extra_namespaces: [ "trading212" ]
      )

      true
    rescue => e
      DebugLogEntry.capture(
        category: "sync",
        level: "error",
        message: "Trading212Account::ActivitiesProcessor - Failed to process transaction #{transaction[:reference]}: #{e.message}",
        source: "trading212",
        family: @trading212_account.trading212_item.family,
        provider_key: "trading212",
        metadata: { reference: transaction[:reference], trading212_account_id: @trading212_account.id }
      )
      false
    end

    # The trade is stored in the instrument's currency, like its price. T212
    # reports what the fill moved in the wallet (walletImpact.netValue, fees
    # included) in the account currency, so that figure becomes the exchange
    # rate and the cash balance changes by exactly the amount T212 booked.
    # Returns the unsigned amount and the rate into the account currency.
    def trade_amount_and_rate(order, fill, instrument_ccy, gross_value)
      wallet     = (fill[:walletImpact] || {}).with_indifferent_access
      net_value  = (parse_decimal(wallet[:netValue]) || parse_decimal(order[:filledValue]))&.abs
      wallet_ccy = wallet[:currency].presence || order[:currency].presence || currency

      return [ gross_value, nil ] if net_value.nil? || net_value.zero?
      return [ net_value, nil ] if wallet_ccy == instrument_ccy
      return [ gross_value, nil ] if wallet_ccy != currency || gross_value.zero?

      [ gross_value, (net_value / gross_value).to_f ]
    end

    def classify_transaction(type, amount)
      case type
      when DEPOSIT_TYPE
        [ "Contribution", -amount.abs ]
      when WITHDRAW_TYPE
        [ "Withdrawal", amount.abs ]
      when *INTEREST_TYPES
        [ "Interest", -amount.abs ]
      when FEE_TYPE
        [ "Fee", amount.abs ]
      end
    end

    def build_order_name(ticker, signed_quantity, transfer:)
      type = signed_quantity.negative? ? "sell" : "buy"
      type = signed_quantity.negative? ? "transfer_out" : "transfer_in" if transfer
      Trade.build_name(type, signed_quantity, ticker)
    end

    def build_dividend_name(security)
      security ? "Dividend from #{security.ticker}" : "Dividend"
    end
end
