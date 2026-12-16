# frozen_string_literal: true

# Imports a Pluggy investment container's movements (raw_activities_payload,
# each tagged with its investment's "investmentId") as trades on the
# investment's security.
#
# Pluggy investments hold no cash, so each trade's money is paid from, or to,
# an account elsewhere. The cash every imported trade moved is kept in
# #movements, for PluggyAccount::Investments::CashRouter to book and settle.
#
# Pluggy's movement types (docs.pluggy.ai, investment transactions): BUY is an
# application, SELL a withdrawal, AMORTIZATION a partial return of principal.
# `amount` is gross; `netAmount` is what is left after the expenses withheld
# (income tax, IOF). INTEREST is not imported: with no cash in the investment,
# income is paid to the bank account, which reports it, and Nubank sends a
# Tesouro coupon's INTEREST with the position's value as its amount, not the
# coupon's. TAX and TRANSFER are not imported either: nothing documents how
# they change the position.
class PluggyAccount::Investments::ActivitiesProcessor
  include PluggyAccount::DataHelpers
  include PluggyAccount::Investments::DataHelpers

  SOURCE = "pluggy"
  SELL_TYPES = %w[SELL AMORTIZATION].freeze

  # The cash a trade moved, as its bank side shows it: positive for money
  # that left the bank (a purchase), negative for money that reached it (a
  # redemption). `key` is its cash entry's external id.
  Movement = Data.define(:key, :date, :currency, :amount, :name, :extra)

  attr_reader :movements

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
    @movements = []
  end

  def process
    counts = { trades: 0, skipped: 0, failed: 0 }
    return counts if account.nil?

    activities.each do |activity|
      if process_activity(activity.with_indifferent_access)
        counts[:trades] += 1
      else
        counts[:skipped] += 1
      end
    rescue => e
      counts[:failed] += 1
      Rails.logger.error "PluggyAccount::Investments::ActivitiesProcessor - #{e.class}: #{e.message} (movement #{activity['id']})"
    end
    counts
  end

  private

    def account
      @pluggy_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def activities
      Array(@pluggy_account.raw_activities_payload).select { |activity| activity.is_a?(Hash) && activity["investmentId"].present? }
    end

    def investments_by_id
      @investments_by_id ||= Array(@pluggy_account.raw_holdings_payload).index_by { |investment| investment["id"] }
    end

    def process_activity(data)
      investment = investments_by_id[data[:investmentId]]&.with_indifferent_access
      return false if investment.nil? || data[:id].blank?

      date = parse_date(data[:date]) || parse_date(data[:tradeDate])
      gross = parse_decimal(data[:amount])&.abs
      return false if date.nil? || gross.nil?

      net = parse_decimal(data[:netAmount])&.abs || gross
      currency = (investment[:currencyCode] || account.currency).to_s.upcase
      entry = { data:, investment:, date:, gross:, net:, currency: }

      case movement_type(data)
      when "BUY" then import_buy(**entry)
      when *SELL_TYPES then import_sell(**entry)
      else
        Rails.logger.info "PluggyAccount::Investments::ActivitiesProcessor - Not importing #{data[:type]} movement #{data[:id]}"
        false
      end
    end

    # Pluggy's `movementType` is the cash direction from the holder's side:
    # CREDIT when money goes into the position, DEBIT when it leaves it. Nubank
    # reports each Tesouro Direto coupon as a BUY with a DEBIT movement whose
    # quantity is the whole position and whose amount is the position's value,
    # not the coupon paid. Money leaving the position is no purchase, and the
    # payout is not in it, so it is not imported, like INTEREST.
    def movement_type(data)
      type = data[:type].to_s.upcase
      type == "BUY" && data[:movementType].to_s.upcase == "DEBIT" ? "POSITION_DEBIT" : type
    end

    def import_buy(data:, investment:, date:, gross:, net:, currency:)
      security, quantity, price = trade_terms(data, investment, gross)
      return false unless security

      entry = import_adapter.import_trade(
        external_id: data[:id].to_s, source: SOURCE, security:, quantity:, price:, amount: gross,
        currency:, date:, name: investment_name(investment), activity_label: "Buy"
      )
      move_cash(data, :in, amount: gross, investment:, date:, currency:)
      entry
    end

    # A redemption books what reached the holder; the expenses withheld are the
    # trade's fee, so gross - fee - net leaves no cash behind.
    def import_sell(data:, investment:, date:, gross:, net:, currency:)
      security, quantity, price = trade_terms(data, investment, gross)
      return false unless security

      # Zero, not nil, when nothing was withheld: nil keeps the fee an earlier
      # version of the movement had.
      fee = [ gross - net, 0 ].max
      entry = import_adapter.import_trade(
        external_id: data[:id].to_s, source: SOURCE, security:, quantity: -quantity, price:, amount: -net,
        fee:, currency:, date:, name: investment_name(investment), activity_label: "Sell"
      )
      move_cash(data, :out, amount: -net, investment:, date:, currency:)
      entry
    end

    # Recorded only once the trade is in, so a trade that fails leaves no
    # cash entry behind.
    def move_cash(data, direction, amount:, investment:, date:, currency:, extra: nil)
      @movements << Movement.new(key: "#{data[:id]}:#{direction}", date:, currency:, amount:, name: investment_name(investment), extra:)
    end

    # The investment's security, as HoldingsProcessor keys it, with the units
    # moved and their unit price. Pluggy's `value` is the unit price
    # (quantity * value == amount). A movement without units is counted in
    # the position's own: its amount over its unit price, else over the unit
    # price the position has now, so its price stays comparable with the
    # position's other prices. With no unit price anywhere it is one unit at
    # its amount, as such a position itself is booked.
    def trade_terms(data, investment, gross)
      security = resolve_security(security_key(investment), investment)
      quantity = positive_decimal(data[:quantity])
      price = positive_decimal(data[:value])
      price ||= gross / quantity if quantity
      price ||= positive_decimal(investment[:value])
      quantity ||= price && gross.positive? ? gross / price : 1
      [ security, quantity, price || gross / quantity ]
    end

    def positive_decimal(value)
      decimal = parse_decimal(value)&.abs
      decimal if decimal&.positive?
    end

    def investment_name(investment)
      investment[:name].presence || investment[:id]
    end
end
