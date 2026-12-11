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
# A fixed-income title that matures and is reapplied the same day comes as a
# SELL of the old position and a BUY of a new one for the same money. No
# cash left the bank, so that pair books its two trades and no cash entries
# (#reinvestment_pairs), as Sharesight books no offset for a movement that
# nets to zero.
#
# Some fixed-income positions come with no BUY at all, though they report
# when and how much was applied. Such a position gets a synthetic purchase
# (#import_synthetic_buys) so its application can be paired with the bank's
# side like any other; the first real BUY Pluggy sends later takes its
# place (#adopt_synthetic_buys).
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
  FIXED_INCOME = "FIXED_INCOME"
  SYNTHETIC_PREFIX = "synthetic-"
  REINVESTMENT_TOLERANCE = BigDecimal("0.01")

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def process
    counts = { trades: 0, skipped: 0, failed: 0 }
    return counts if account.nil?

    adopt_synthetic_buys
    activities.each do |activity|
      if process_activity(activity.with_indifferent_access, reinvested: reinvestment_pairs.key?(activity["id"].to_s))
        counts[:trades] += 1
      else
        counts[:skipped] += 1
      end
    rescue => e
      counts[:failed] += 1
      Rails.logger.error "PluggyAccount::Investments::ActivitiesProcessor - #{e.class}: #{e.message} (movement #{activity['id']})"
    end
    remove_reinvested_cash
    counts[:trades] += import_synthetic_buys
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

    def process_activity(data, reinvested: false)
      investment = investments_by_id[data[:investmentId]]&.with_indifferent_access
      return false if investment.nil? || data[:id].blank?

      date = parse_date(data[:date]) || parse_date(data[:tradeDate])
      gross = parse_decimal(data[:amount])&.abs
      return false if date.nil? || gross.nil?

      net = parse_decimal(data[:netAmount])&.abs || gross
      currency = (investment[:currencyCode] || account.currency).to_s.upcase
      entry = { data:, investment:, date:, gross:, net:, currency:, reinvested: }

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

    def import_buy(data:, investment:, date:, gross:, net:, currency:, reinvested: false)
      security, quantity, price = trade_terms(data, investment, gross)
      return false unless security

      # The trade and its cash entry stand or fall together.
      Account.transaction do
        import_cash(data, :in, amount: -gross, label: "Contribution", investment:, date:, currency:) unless reinvested || keep_paired_cash?(data, gross)
        import_adapter.import_trade(
          external_id: data[:id].to_s, source: SOURCE, security:, quantity:, price:, amount: gross,
          currency:, date:, name: investment_name(investment), activity_label: reinvested ? "Reinvestment" : "Buy"
        )
      end
    end

    # A redemption books what reached the holder; the expenses withheld are the
    # trade's fee, so gross - fee - net leaves no cash behind.
    def import_sell(data:, investment:, date:, gross:, net:, currency:, reinvested: false)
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
        import_cash(data, :out, amount: net, label: "Withdrawal", investment:, date:, currency:, kind: "funds_movement") unless reinvested
      end
    end

    def import_cash(data, direction, amount:, label:, investment:, date:, currency:, kind: nil, extra: nil)
      import_adapter.import_transaction(
        external_id: "#{data[:id]}:#{direction}", source: SOURCE, amount:, currency:, date:,
        name: investment_name(investment), investment_activity_label: label, kind:, extra:
      )
    end

    # A fixed-income position Pluggy lists with no purchase of its own, read
    # from a complete snapshot, gets one on the day and for the amount it
    # reports (#reported_purchase), under ids "synthetic-<investment id>"
    # (the trade) and "...:in" (its Contribution), flagged in extra. A
    # position with any SELL or amortization is left alone for now: its
    # units before the purchase would go negative.
    def import_synthetic_buys
      return 0 unless @pluggy_account.activities_fetch_pending?

      fixed_income_investments.count do |investment|
        next false unless synthetic_buy_needed?(investment)

        purchase = reported_purchase(investment)
        data = { id: synthetic_id(investment), investmentId: investment[:id], quantity: purchase[:quantity], value: purchase[:price] }.with_indifferent_access
        currency = (investment[:currencyCode] || account.currency).to_s.upcase
        Account.transaction do
          import_cash(data, :in, amount: -purchase[:amount], label: "Contribution", investment:, date: purchase[:date], currency:,
                      extra: { "pluggy" => { "synthetic" => true } })
          entry = import_adapter.import_trade(
            external_id: data[:id], source: SOURCE, security: resolve_security(security_ticker(investment), investment),
            quantity: purchase[:quantity], price: purchase[:price], amount: purchase[:amount], currency:, date: purchase[:date],
            name: investment_name(investment), activity_label: "Buy"
          )
          entry.trade.update!(extra: entry.trade.extra.merge("pluggy" => { "synthetic" => true }))
        end
        true
      rescue => e
        Rails.logger.error "PluggyAccount::Investments::ActivitiesProcessor - #{e.class}: #{e.message} (synthetic purchase of #{investment[:id]})"
        false
      end
    end

    def synthetic_buy_needed?(investment)
      return false if reported_purchase(investment).nil?
      return false if activities.any? { |a| a["investmentId"] == investment[:id] && (movement_type(a.with_indifferent_access) == "BUY" || a["type"].to_s.upcase.in?(SELL_TYPES)) }

      security = resolve_security(security_ticker(investment), investment)
      security.present? && !account.entries.where(source: SOURCE, entryable_type: "Trade")
        .where.not("entries.external_id LIKE ?", "#{SYNTHETIC_PREFIX}%")
        .joins("INNER JOIN trades ON trades.id = entries.entryable_id").exists?(trades: { security_id: security.id })
    end

    # The first real BUY of a position bought synthetically takes the
    # synthetic entries' place: both are given its id, so the next import
    # updates them, keeping the user's edits and a transfer already made.
    def adopt_synthetic_buys
      fixed_income_investments.each do |investment|
        synthetic = account.entries.find_by(source: SOURCE, external_id: synthetic_id(investment), entryable_type: "Trade")
        next unless synthetic

        real = activities.map(&:with_indifferent_access)
          .select { |a| a[:investmentId] == investment[:id] && movement_type(a) == "BUY" && !reinvestment_pairs.key?(a[:id].to_s) }
          .min_by { |a| [ parse_date(a[:date]) || Date.new(9999), a[:id].to_s ] }
        next unless real

        Account.transaction do
          synthetic.update!(external_id: real[:id].to_s)
          account.entries.find_by(source: SOURCE, external_id: "#{synthetic_id(investment)}:in")&.update!(external_id: "#{real[:id]}:in")
        end
      end
    end

    # A synthetic Contribution already in a transfer keeps the amount it was
    # paired at when the real purchase says otherwise; the difference goes to
    # the log for support.
    def keep_paired_cash?(data, gross)
      entry = account.entries.find_by(source: SOURCE, external_id: "#{data[:id]}:in", entryable_type: "Transaction")
      return false unless entry&.transaction&.extra&.dig("pluggy", "synthetic")
      return false unless entry.transaction.transfer_as_inflow || entry.transaction.transfer_as_outflow
      return false if entry.amount.abs == gross

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Pluggy's purchase #{data[:id]} differs from the synthetic one already in a transfer; the transfer's amount is kept",
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_account.pluggy_item.family,
        account_provider: @pluggy_account.account_provider,
        metadata: { pluggy_account_id: @pluggy_account.id, movement_id: data[:id], synthetic_amount: entry.amount.abs.to_s, real_amount: gross.to_s }
      )
      true
    end

    def fixed_income_investments
      Array(@pluggy_account.raw_holdings_payload).select { |investment| investment.is_a?(Hash) && fixed_income?(investment) && investment["id"].present? }
        .map(&:with_indifferent_access)
    end

    def synthetic_id(investment)
      "#{SYNTHETIC_PREFIX}#{investment[:id]}"
    end

    def security_ticker(investment)
      investment[:code] || investment[:isin] || investment[:id]
    end

    # The investment's security, as HoldingsProcessor keys it, with the units
    # moved and their unit price. Pluggy's `value` is the unit price
    # (quantity * value == amount); without units the movement is one unit at
    # its amount.
    def trade_terms(data, investment, gross)
      security = resolve_security(security_ticker(investment), investment)
      quantity = parse_decimal(data[:quantity])&.abs
      quantity = 1 if quantity.nil? || quantity.zero?
      price = parse_decimal(data[:value])&.abs || (gross / quantity)
      [ security, quantity, price ]
    end

    # Same-day reapplications of fixed income, by movement id (:sell or :buy).
    # A SELL that empties a fixed-income position pairs with a BUY of another
    # fixed-income position on the same day, in the same currency, whose
    # gross is within a cent of what the SELL paid out, and only when each is
    # the other's one candidate (Redbark's rule): two look-alikes on one day
    # stay apart. The whole payload is read on every sync, so a pair is seen
    # again however the window falls. A real redemption and an application of
    # the same value on one day read as a reapplication too; then no
    # transfer is suggested for them, which is the cost of the rule. A pair
    # is all or nothing: when the user worked on the cash an earlier sync
    # booked for either side, both keep their cash, as before, rather than
    # leave one side's alone.
    def reinvestment_pairs
      @reinvestment_pairs ||= begin
        sells = activities.select { |a| reinvestable_sell?(a.with_indifferent_access) }.map(&:with_indifferent_access)
        buys = activities.select { |a| reinvestable_buy?(a.with_indifferent_access) }.map(&:with_indifferent_access)
        candidates = ->(movement, others, same) { others.select { |other| same.call(movement, other) } }
        same = ->(sell, buy) do
          sell[:investmentId] != buy[:investmentId] && movement_day(sell) == movement_day(buy) &&
            movement_currency(sell) == movement_currency(buy) &&
            (sell_net(sell) - parse_decimal(buy[:amount]).abs).abs <= REINVESTMENT_TOLERANCE
        end

        sells.each_with_object({}) do |sell, pairs|
          matches = candidates.call(sell, buys, same)
          next unless matches.one?

          buy = matches.first
          next unless candidates.call(buy, sells, ->(b, s) { same.call(s, b) }).one?

          next if cash_worked_on?("#{sell[:id]}:out") || cash_worked_on?("#{buy[:id]}:in")

          pairs[sell[:id].to_s] = :sell
          pairs[buy[:id].to_s] = :buy
        end
      end
    end

    def reinvestable_sell?(data)
      investment = investments_by_id[data[:investmentId]]
      data[:type].to_s.upcase == "SELL" && fixed_income?(investment) && emptied?(investment) &&
        movement_day(data).present? && parse_decimal(data[:amount]).present?
    end

    def reinvestable_buy?(data)
      movement_type(data.with_indifferent_access) == "BUY" && fixed_income?(investments_by_id[data[:investmentId]]) &&
        movement_day(data).present? && parse_decimal(data[:amount]).present?
    end

    def fixed_income?(investment)
      investment.present? && investment["type"].to_s.upcase == FIXED_INCOME
    end

    # A position Pluggy reports as fully redeemed, or with nothing left in it.
    def emptied?(investment)
      investment["status"].to_s.upcase == "TOTAL_WITHDRAWAL" ||
        parse_decimal(investment["quantity"])&.zero? || parse_decimal(investment["balance"])&.zero?
    end

    def movement_day(data)
      parse_date(data[:date]) || parse_date(data[:tradeDate])
    end

    def movement_currency(data)
      (investments_by_id[data[:investmentId]]&.dig("currencyCode") || account.currency).to_s.upcase
    end

    def sell_net(data)
      (parse_decimal(data[:netAmount]) || parse_decimal(data[:amount])).abs
    end

    # The Contribution and Withdrawal an earlier sync booked for a pair it did
    # not know yet. #reinvestment_pairs leaves out a pair whose cash the user
    # worked on or put in a transfer, so what is left here is Sure's own.
    def remove_reinvested_cash
      return if reinvestment_pairs.empty?

      external_ids = reinvestment_pairs.map { |id, side| "#{id}:#{side == :buy ? 'in' : 'out'}" }
      account.entries.where(source: SOURCE, external_id: external_ids, entryable_type: "Transaction").find_each(&:destroy!)
    end

    def cash_worked_on?(external_id)
      entry = account.entries.find_by(source: SOURCE, external_id: external_id, entryable_type: "Transaction")
      entry.present? && worked_on?(entry)
    end

    def worked_on?(entry)
      transaction = entry.entryable
      entry.protected_from_sync? || entry.notes.present? || entry.locked_attributes.present? ||
        entry.parent_entry_id.present? || entry.child_entries.exists? ||
        (transaction.locked_attributes.keys - %w[kind]).any? || transaction.taggings.exists? ||
        transaction.transfer_as_inflow.present? || transaction.transfer_as_outflow.present?
    end

    def investment_name(investment)
      investment[:name].presence || investment[:id]
    end
end
