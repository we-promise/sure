# frozen_string_literal: true

class WebullAccount::ActivitiesProcessor
  include WebullAccount::DataHelpers

  # Cash rows that settle a trade are skipped: the fill already moved the cash.
  CASH_LABELS = [
    [ /TRADE|BUY|SELL|ORDER|FILL|EXECUTION/, nil ],
    [ /DIV/, "Dividend" ],
    [ /INTEREST/, "Interest" ],
    [ /FEE|COMMISSION|TAX/, "Fee" ],
    [ /WITHDRAW|DISBURSE|ACH_OUT|WIRE_OUT|OUTGOING/, "Withdrawal" ],
    [ /DEPOSIT|CONTRIBUT|ACH_IN|WIRE_IN|INCOMING/, "Contribution" ],
    [ /TRANSFER|ACAT|JOURNAL/, "Transfer" ]
  ].freeze

  INFLOW_LABELS = %w[Dividend Interest Contribution].freeze
  OUTFLOW_LABELS = %w[Withdrawal Fee].freeze

  def initialize(webull_account)
    @webull_account = webull_account
  end

  def process
    @trades_count = 0
    @transactions_count = 0
    return { trades: 0, transactions: 0 } unless account

    Array(@webull_account.raw_activities_payload).each do |record|
      data = record.to_h.with_indifferent_access
      data[:kind] == "order" ? process_fill(data) : process_cash(data)
    rescue => e
      Rails.logger.error "WebullAccount::ActivitiesProcessor - Failed to process activity: #{e.class} - #{e.message}"
    end

    { trades: @trades_count, transactions: @transactions_count }
  end

  def self.cash_label(data)
    type = [ data[:activity_type], data[:activity_sub_type] ].compact.join(" ").upcase
    match = CASH_LABELS.find { |pattern, _| type.match?(pattern) }
    match ? match.last : "Other"
  end

  private

    def account
      @webull_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def process_fill(data)
      return if data[:instrument_type].to_s.match?(WebullAccount::HoldingsProcessor::UNSUPPORTED_INSTRUMENT)

      ticker = data[:symbol].presence
      quantity = parse_decimal(data[:filled_quantity])
      price = parse_decimal(data[:filled_price])
      date = first_date(data[:filled_time_at], data[:filled_time], data[:place_time_at], data[:place_time])
      return if ticker.blank? || quantity.nil? || price.nil? || date.nil?

      security = resolve_security(ticker, name: data[:symbol_name])
      return unless security

      sell = data[:side].to_s.upcase.start_with?("SELL")
      signed_quantity = sell ? -quantity.abs : quantity.abs
      fee = order_fee(data)

      result = import_adapter.import_trade(
        external_id: data[:external_id],
        security: security,
        quantity: signed_quantity,
        price: price,
        amount: signed_quantity * price + fee.to_d,
        currency: extract_currency(data, fallback: account.currency),
        date: date,
        fee: fee,
        source: "webull",
        activity_label: sell ? "Sell" : "Buy"
      )
      @trades_count += 1 if result
    end

    def process_cash(data)
      label = self.class.cash_label(data)
      return if label.nil?

      net = parse_decimal(data[:net_amount]) || parse_decimal(data[:gross_amount])
      date = first_date(data[:settle_date], data[:trade_date], data[:biz_time])
      return if net.nil? || date.nil?

      result = import_adapter.import_transaction(
        external_id: data[:external_id],
        amount: signed_cash_amount(net, label),
        currency: extract_currency(data, fallback: account.currency),
        date: date,
        name: cash_name(data, label),
        source: "webull",
        investment_activity_label: label
      )
      @transactions_count += 1 if result
    end

    # Sure stores outflows as positive amounts and inflows as negative ones.
    def signed_cash_amount(net, label)
      if INFLOW_LABELS.include?(label)
        -net.abs
      elsif OUTFLOW_LABELS.include?(label)
        net.abs
      else
        -net
      end
    end

    def cash_name(data, label)
      data[:description].presence || [ label, data[:symbol].presence ].compact.join(" - ")
    end

    def order_fee(data)
      commission = parse_decimal(data.dig(:commission, :actual_commission)) || 0
      fees = Array(data[:fees]).sum { |fee| parse_decimal(fee.to_h.with_indifferent_access[:actual_value]) || 0 }
      total = commission + fees
      total.zero? ? nil : total.abs
    end

    def first_date(*values)
      values.compact_blank.lazy.map { |value| parse_webull_time(value) }.find(&:itself)
    end

    def parse_webull_time(value)
      if value.to_s.match?(/\A\d{12,}\z/)
        Time.zone.at(value.to_i / 1000.0).in_time_zone(account.family.timezone).to_date
      else
        parse_date(value.to_s, family: account.family)
      end
    end
end
