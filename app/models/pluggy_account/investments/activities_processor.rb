# frozen_string_literal: true

# Imports a Pluggy investment container's movements (raw_activities_payload,
# each tagged with its investment's "investmentId") as trades on the
# investment's security.
#
# A brokerage reports its own cash ledger (deposits, withdrawals, income),
# which other providers import as is. Pluggy investments hold no cash: a
# purchase is paid from, and a redemption paid to, an account elsewhere,
# usually the bank's checking account. So every trade comes with the cash
# entries a brokerage would have reported, labelled the same way: a
# Contribution brings a purchase's money in, a Withdrawal takes a
# redemption's out. The account's cash stays at zero on every date, and Sure
# classifies and pairs those entries with the checking account's side like
# any other provider's (an investment contribution, or a transfer).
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

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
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

      date = movement_date(data[:date]) || movement_date(data[:tradeDate])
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

      # The trade and its cash entry stand or fall together.
      Account.transaction do
        import_cash(data, :in, amount: -gross, label: "Contribution", investment:, date:, currency:)
        import_adapter.import_trade(
          external_id: data[:id].to_s, source: SOURCE, security:, quantity:, price:, amount: gross,
          currency:, date:, name: investment_name(investment), activity_label: "Buy"
        )
      end
    end

    # A redemption books what reached the holder; the expenses withheld are the
    # trade's fee, so gross - fee - net leaves no cash behind.
    def import_sell(data:, investment:, date:, gross:, net:, currency:)
      security, quantity, price = trade_terms(data, investment, gross)
      return false unless security

      # Zero, not nil, when nothing was withheld: nil keeps the fee an earlier
      # version of the movement had.
      fee = [ gross - net, 0 ].max
      Account.transaction do
        import_adapter.import_trade(
          external_id: data[:id].to_s, source: SOURCE, security:, quantity: -quantity, price:, amount: -net,
          fee:, currency:, date:, name: investment_name(investment), activity_label: "Sell"
        )
        # A brokerage withdrawal no transfer explains counts as spending. A
        # Pluggy investment's redemption always goes to an account, never to
        # spending, so until it is paired it is a funds movement: a bank may
        # pay several redemptions in one credit, which no pair can match.
        import_cash(data, :out, amount: net, label: "Withdrawal", investment:, date:, currency:, kind: "funds_movement")
      end
    end

    def import_cash(data, direction, amount:, label:, investment:, date:, currency:, kind: nil)
      import_adapter.import_transaction(
        external_id: "#{data[:id]}:#{direction}", source: SOURCE, amount:, currency:, date:,
        name: investment_name(investment), investment_activity_label: label, kind:
      )
    end

    # The investment's security, as HoldingsProcessor keys it, with the units
    # moved and their unit price. Pluggy's `value` is the unit price
    # (quantity * value == amount); without units the movement is one unit at
    # its amount.
    def trade_terms(data, investment, gross)
      ticker = investment[:code] || investment[:isin] || investment[:id]
      security = resolve_security(ticker, investment)
      quantity = parse_decimal(data[:quantity])&.abs
      quantity = 1 if quantity.nil? || quantity.zero?
      price = parse_decimal(data[:value])&.abs || (gross / quantity)
      [ security, quantity, price ]
    end

    # A movement's date is a calendar date Pluggy sends as UTC midnight
    # ("2026-02-18T00:00:00.000Z"). Read in the family's time zone west of UTC
    # it would fall on the day before, so the date is taken as written.
    def movement_date(value)
      Date.iso8601(value.to_s[0, 10])
    rescue Date::Error
      nil
    end

    def investment_name(investment)
      investment[:name].presence || investment[:id]
    end
end
