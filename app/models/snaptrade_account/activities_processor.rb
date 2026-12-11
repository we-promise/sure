class SnaptradeAccount::ActivitiesProcessor
  include SnaptradeAccount::DataHelpers

  # Two legs whose units differ by no more than this are taken to cancel:
  # providers can report the same quantity with a float's rounding.
  CANCELLING_QUANTITY_TOLERANCE = BigDecimal("0.000001")

  # Declarative configuration for SnapTrade activity types.
  # Defines category (:trade, :unit_dependent, :share_movement, or :cash), investment activity label
  # (trade_label, when given, labels a row imported as a trade instead), quantity signing convention
  # (:buy, :sell, or :preserve), and amount handling (:unconditional, :if_absent, or nil).
  ACTIVITY_RULES = {
    # Buys
    "BUY" => { category: :trade, label: "Buy", sign: :buy },

    # Sells
    "SELL" => { category: :trade, label: "Sell", sign: :sell },

    # Reinvestments
    "REI" => { category: :trade, label: "Reinvestment", sign: :buy },
    "REINVEST" => { category: :trade, label: "Reinvestment", sign: :buy },

    # Options
    "OPTION_BUY" => { category: :trade, label: "Buy", sign: :buy },
    "OPTION_SELL" => { category: :trade, label: "Sell", sign: :sell },
    "OPTIONASSIGNMENT" => { category: :trade, label: "Other", sign: :sell },
    "ASSIGNED" => { category: :trade, label: "Other", sign: :sell },
    "OPTIONEXERCISE" => { category: :trade, label: "Other", sign: :preserve },
    "EXERCISED" => { category: :trade, label: "Other", sign: :preserve },
    "OPTIONEXPIRATION" => { category: :trade, label: "Other", sign: :preserve, zero_amount: :unconditional },
    "EXPIRED" => { category: :trade, label: "Other", sign: :preserve, zero_amount: :unconditional },

    # Stock dividends and splits
    "STOCK_DIVIDEND" => { category: :trade, label: "Dividend", sign: :buy, zero_amount: :unconditional },
    "SPLIT" => { category: :trade, label: "Other", sign: :buy, zero_amount: :unconditional },
    "REVERSE_SPLIT" => { category: :trade, label: "Other", sign: :sell, zero_amount: :unconditional },
    "SPLIT_REVERSE" => { category: :trade, label: "Other", sign: :sell, zero_amount: :unconditional },
    "SPINOFF" => { category: :trade, label: "Other", sign: :buy, zero_amount: :unconditional },
    "SPIN_OFF" => { category: :trade, label: "Other", sign: :buy, zero_amount: :unconditional },

    # Asset transfers
    "EXTERNAL_ASSET_TRANSFER_IN" => { category: :trade, label: "Transfer", sign: :buy, zero_amount: :unconditional },
    "EXTERNAL_ASSET_TRANSFER_OUT" => { category: :trade, label: "Transfer", sign: :sell, zero_amount: :unconditional },
    "INTERNAL_ASSET_TRANSFER_IN" => { category: :trade, label: "Transfer", sign: :buy, zero_amount: :unconditional },
    "INTERNAL_ASSET_TRANSFER_OUT" => { category: :trade, label: "Transfer", sign: :sell, zero_amount: :unconditional },

    # Account credits: cashback paid into an account, fee refunds, sign-up bonuses
    # (Wealthsimple). SnapTrade signs them from the account side, positive when
    # money comes in; without a rule that amount was stored as an expense.
    "REIMBURSEMENT" => { category: :cash, label: "Other", cash_flow: :invert },
    "PROMOTION" => { category: :cash, label: "Other", cash_flow: :invert },

    # Unit-dependent types:
    # When units are present and non-zero, treated as a trade preserving signed units.
    # When units are nil/zero, treated as a cash activity.
    "ADJUSTMENT" => { category: :unit_dependent, label: "Other", sign: :preserve, zero_amount: :unconditional, cash_flow: :invert },
    "STOCK_MERGER" => { category: :unit_dependent, label: "Other", sign: :preserve, zero_amount: :if_absent, cash_flow: :invert },
    "MERGER" => { category: :unit_dependent, label: "Other", sign: :preserve, zero_amount: :if_absent, cash_flow: :invert },
    "CORP_ACTION" => { category: :unit_dependent, label: "Other", sign: :preserve, zero_amount: :if_absent, cash_flow: :invert },

    # Share-movement types (a journal, a transfer or an unclassified activity can move cash or shares):
    # When units are present and non-zero and the row carries no cash, treated as shares moving
    # in or out, such as a stock plan depositing vested shares: a zero-cash trade with signed units,
    # labelled Transfer because the shares were neither bought nor sold.
    # Otherwise treated as a cash activity, since beside cash what the units mean is unknown
    # (a 401(k) payroll contribution arrives as a TRANSFER with units and its cash amount).
    "JOURNAL" => { category: :share_movement, label: "Other", trade_label: "Transfer", sign: :preserve, zero_amount: :unconditional },
    "OTHER" => { category: :share_movement, label: "Other", trade_label: "Transfer", sign: :preserve, zero_amount: :unconditional },
    "TRANSFER" => { category: :share_movement, label: "Transfer", sign: :preserve, zero_amount: :unconditional, cash_flow: :invert },
    "TRANSFER_IN" => { category: :share_movement, label: "Transfer", sign: :buy, zero_amount: :unconditional, cash_flow: :inflow },
    "TRANSFER_OUT" => { category: :share_movement, label: "Transfer", sign: :sell, zero_amount: :unconditional, cash_flow: :outflow },

    # Cash activities
    #
    # Income, fee and tax types can move either way (a dividend reversal, interest
    # charged on a margin debit, a fee rebate, a tax refund), so they keep the
    # provider's sign (:invert) and their label. Totals and Portfolio::FlowClassifier
    # sum labelled amounts signed, so a reversal or a charge nets against the label.
    "DIVIDEND" => { category: :cash, label: "Dividend", cash_flow: :invert },
    "DIV" => { category: :cash, label: "Dividend", cash_flow: :invert },
    "CONTRIBUTION" => { category: :cash, label: "Contribution", cash_flow: :inflow },
    "WITHDRAWAL" => { category: :cash, label: "Withdrawal", cash_flow: :outflow },
    "INTERNAL_CASH_TRANSFER_IN" => { category: :cash, label: "Transfer", cash_flow: :inflow },
    "INTERNAL_CASH_TRANSFER_OUT" => { category: :cash, label: "Transfer", cash_flow: :outflow },
    "INTEREST" => { category: :cash, label: "Interest", cash_flow: :invert },
    "FEE" => { category: :cash, label: "Fee", cash_flow: :invert },
    "TAX" => { category: :cash, label: "Fee", cash_flow: :invert },
    "CASH" => { category: :cash, label: "Contribution", cash_flow: :inflow },
    "REBATE" => { category: :cash, label: "Other", cash_flow: :inflow },
    "RETURN_OF_CAPITAL" => { category: :cash, label: "Dividend", cash_flow: :invert },
    "DISTRIBUTION" => { category: :cash, label: "Dividend", cash_flow: :invert },
    "SUBSTITUTE_DIVIDEND" => { category: :cash, label: "Dividend", cash_flow: :invert },

    # Card accounts (SnapTrade's LOC category) sign these from the account's
    # perspective: purchases negative, refunds and payments positive.
    "POSDEBIT" => { category: :cash, label: "Other", cash_flow: :outflow },
    "POSCREDIT" => { category: :cash, label: "Other", cash_flow: :inflow },
    "PAYMENT" => { category: :cash, label: "Other", cash_flow: :invert },

    # Card activities (Wealthsimple). Direction comes from the description, see normalize_card_activity.
    "CREDIT_CARD" => { category: :cash, label: "Other", cash_flow: :card },
    "PREPAID_CARD" => { category: :cash, label: "Other", cash_flow: :card }
  }.freeze

  # "CREDIT_CARD PURCHASE: <merchant>", "CREDIT_CARD REFUND: <merchant>", "CREDIT_CARD PAYMENT"
  CARD_DESCRIPTION = /\A(?:CREDIT_CARD|PREPAID_CARD)\s+(PURCHASE|PAYMENT|REFUND)\b:?\s*(.*)\z/m

  SNAPTRADE_TYPE_TO_LABEL = ACTIVITY_RULES.transform_values { |r| r[:label] }.freeze

  def initialize(snaptrade_account)
    @snaptrade_account = snaptrade_account
  end

  def process
    activities_data, split_fill_copies = dedupe_split_fills(dedupe_card_activities(@snaptrade_account.raw_activities_payload))
    return { trades: 0, transactions: 0, failed: 0 } if activities_data.blank?

    Rails.logger.info "SnaptradeAccount::ActivitiesProcessor - Processing #{activities_data.size} activities"

    @trades_count = 0
    @transactions_count = 0
    @failed_count = 0
    @failed_activity_ids = Set.new
    movement_legs = share_movement_legs(activities_data)
    # A movement whose stored trade is protected from sync is left as the
    # user has it: neither matched nor imported again
    @protected_movement_ids = protected_trade_ids(movement_legs.map { |leg| leg[:id] })
    @cancelled_movement_ids = cancelled_share_movement_ids(movement_legs.reject { |leg| @protected_movement_ids.include?(leg[:id]) })

    activities_data.each do |activity_data|
      process_activity(activity_data.with_indifferent_access)
    rescue => e
      @failed_count += 1
      activity = activity_data.is_a?(Hash) ? activity_data.with_indifferent_access : {}
      @failed_activity_ids << activity[:id].to_s if activity[:id].present?
      capture_debug_log(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to process activity #{activity[:id]}: #{e.message}",
        metadata: {
          activity_id: activity[:id]&.to_s,
          activity_type: activity[:type],
          error_class: e.class.name,
          backtrace: e.backtrace&.first(5)
        }
      )
    end
    remove_split_fill_copies(split_fill_copies)

    { trades: @trades_count, transactions: @transactions_count, failed: @failed_count }
  end

  private

    def account
      @snaptrade_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    # Support-relevant events go to /settings/debug rather than the Rails log
    def capture_debug_log(message:, category: "provider_sync", level: "warn", metadata: {})
      DebugLogEntry.capture(
        category: category,
        level: level,
        message: message,
        source: self.class.name,
        provider_key: "snaptrade",
        family: @snaptrade_account.snaptrade_item.family,
        account_provider: @snaptrade_account.account_provider,
        metadata: { snaptrade_account_id: @snaptrade_account.id }.merge(metadata)
      )
    end

    def capture_skipped_trade(reason, description, external_id:, activity_type:, ticker: nil)
      capture_debug_log(
        message: "Skipping trade #{external_id}: #{description}",
        metadata: { activity_id: external_id, activity_type: activity_type, ticker: ticker, reason: reason }.compact
      )
    end

    def process_activity(data)
      # Ensure we have indifferent access
      data = data.with_indifferent_access if data.is_a?(Hash)

      activity_type = (data[:type] || data["type"])&.upcase
      return if activity_type.blank?

      # Get external ID for deduplication
      external_id = (data[:id] || data["id"]).to_s
      return if external_id.blank?

      Rails.logger.info "SnaptradeAccount::ActivitiesProcessor - Processing activity: type=#{activity_type}, id=#{external_id}"

      # Determine if this is a trade or cash activity
      if @protected_movement_ids.include?(external_id)
        Rails.logger.info("SnaptradeAccount::ActivitiesProcessor - Keeping share movement #{external_id}, protected from sync")
      elsif @cancelled_movement_ids.include?(external_id)
        remove_cancelled_movement(external_id)
      elsif emptied_share_movement?(activity_type, data)
        remove_emptied_movement(external_id)
      elsif trade_activity?(activity_type, data)
        process_trade(data, activity_type, external_id)
      else
        process_cash_activity(data, activity_type, external_id)
      end
    end

    def trade_activity?(activity_type, data = {})
      rule = ACTIVITY_RULES[activity_type]
      return false unless rule

      case rule[:category]
      when :trade
        true
      when :unit_dependent
        nonzero_units?(data)
      when :share_movement
        # Only rows that name no cash at all, which the cash path skips
        nonzero_units?(data) && !carries_cash?(data)
      else
        false
      end
    end

    def units(data)
      parse_decimal(data[:units]) || parse_decimal(data["units"]) ||
        parse_decimal(data[:quantity]) || parse_decimal(data["quantity"])
    end

    def nonzero_units?(data)
      units(data)&.nonzero? ? true : false
    end

    def carries_cash?(data)
      !cash_amount(data).nil?
    end

    # A share-movement row that now reports no units (zero or none) and no
    # cash: whatever an earlier sync imported for it moves nothing any more.
    # Units that are there but unreadable say nothing either way, so such a
    # row leaves what an earlier sync imported alone.
    def emptied_share_movement?(activity_type, data)
      return false unless ACTIVITY_RULES.dig(activity_type, :category) == :share_movement && !carries_cash?(data)

      quantity = units(data)
      quantity ? quantity.zero? : [ data[:units], data[:quantity] ].all?(&:blank?)
    end

    def signed_quantity(quantity, rule)
      case rule[:sign]
      when :preserve
        quantity
      when :sell
        -quantity.abs
      else
        quantity.abs
      end
    end

    # Trades are dated by settlement. A share movement has no settlement cycle
    # of its own, and a brokerage can date a deposit after the sale of the very
    # shares it delivered, which would leave the history short of them in
    # between. Shares coming in take the earlier of the two dates and shares
    # going out the later, so a trade dated between the two falls after a
    # deposit and before a withdrawal, never the other way round.
    def activity_date_for(data, rule, quantity)
      settlement_date = parse_date(data[:settlement_date]) || parse_date(data["settlement_date"])
      trade_date = parse_date(data[:trade_date]) || parse_date(data["trade_date"])

      date = if rule[:category] == :share_movement
        dates = [ settlement_date, trade_date ].compact
        quantity.negative? ? dates.max : dates.min
      else
        settlement_date || trade_date
      end

      date || Date.current
    end

    # Share movements that undo each other: two legs moving the same number of
    # shares of one security in opposite directions on the same day, such as a
    # journal between two parts of the account. Together they move nothing,
    # and imported, the inbound leg would still leave the position's cost basis
    # unknown until it is sold out, so neither is imported. Only pairs are
    # matched: three legs that net to nothing are all imported.
    #
    # A leg whose stored trade is protected from sync stays as the user has it,
    # so it is left out of the matching (see #process) and its counterpart is
    # imported too: together they still move nothing. A protected cash entry
    # holds no shares, and its leg is matched as usual.
    def cancelled_share_movement_ids(legs)
      legs.group_by { |leg| leg[:day] }.each_value.with_object(Set.new) do |day_legs, ids|
        inbound, outbound = day_legs.partition { |leg| leg[:qty].positive? }

        outbound.each do |out_leg|
          in_leg = inbound.find { |leg| (leg[:qty] + out_leg[:qty]).abs <= CANCELLING_QUANTITY_TOLERANCE }
          next unless in_leg

          inbound.delete(in_leg)
          ids << in_leg[:id] << out_leg[:id]
        end
      end
    end

    # The rows imported as share movements, each with the day and quantity it
    # is matched on
    def share_movement_legs(activities_data)
      activities_data.filter_map do |activity_data|
        next unless activity_data.is_a?(Hash)

        data = activity_data.with_indifferent_access
        activity_type = data[:type].to_s.upcase
        rule = ACTIVITY_RULES[activity_type]
        next unless rule && rule[:category] == :share_movement && trade_activity?(activity_type, data)

        # Matched on the ticker the trade would be booked on, as two rows of
        # one security can carry its symbol in different shapes, and on the
        # exchange the row names: one ticker on two exchanges can be two
        # securities
        ticker, symbol_data = trade_ticker_and_symbol_data(data)
        next if ticker.blank? || data[:id].blank?

        qty = signed_quantity(units(data), rule)
        # The legs of a journal carry the same dates. Matched on both, as the
        # leg in is booked on the earlier and the leg out on the later: legs
        # that differ in either would not be booked on the same day.
        day = [
          ticker.to_s.upcase,
          extract_exchange(symbol_data).to_s.upcase.presence,
          parse_date(data[:trade_date]),
          parse_date(data[:settlement_date])
        ]
        { id: data[:id].to_s, day: day, qty: qty }
      rescue => e
        # A row the matching cannot read is left to the import below, which
        # skips and logs it, rather than failing every other row with it
        Rails.logger.warn("SnaptradeAccount::ActivitiesProcessor - Not matching activity #{activity_data.try(:[], "id")} as a share movement: #{e.class}")
        nil
      end
    end

    # The ticker an activity trades, the symbol data to resolve it with and
    # the option contract's data: the contract's ticker when the row names
    # one, else the symbol's, whose shape differs between activities and
    # holdings.
    def trade_ticker_and_symbol_data(data)
      ticker, option_data = option_ticker_and_data(data)

      # Extract and normalize symbol data
      # SnapTrade activities have DIFFERENT structure than holdings:
      #   activity.symbol.symbol = "MSTR" (ticker string directly)
      #   activity.symbol.description = name
      # Holdings have deeper nesting: symbol.symbol.symbol = ticker
      raw_symbol_wrapper = data["symbol"] || data[:symbol] || {}
      symbol_wrapper = raw_symbol_wrapper.is_a?(Hash) ? raw_symbol_wrapper.with_indifferent_access : {}

      # Get the symbol field - could be a string (ticker) or nested object
      raw_symbol_data = symbol_wrapper["symbol"] || symbol_wrapper[:symbol]

      # Determine ticker based on data type
      if raw_symbol_data.is_a?(String)
        # Activities: symbol.symbol is the ticker string directly
        fallback_ticker = raw_symbol_data
        underlying_symbol_data = symbol_wrapper # Use the wrapper for description, etc.
      elsif raw_symbol_data.is_a?(Hash)
        # Holdings structure: symbol.symbol is an object with symbol inside
        underlying_symbol_data = raw_symbol_data.with_indifferent_access
        fallback_ticker = underlying_symbol_data["symbol"] || underlying_symbol_data[:symbol]
        fallback_ticker = underlying_symbol_data["raw_symbol"] if fallback_ticker.is_a?(Hash)
      else
        fallback_ticker = nil
        underlying_symbol_data = {}
      end

      if ticker.present?
        # When option_symbol is present, use option_data but merge in underlying symbol
        # metadata as fallback (e.g. exchange, currency, ticker) when option_symbol lacks them.
        symbol_data = underlying_symbol_data.merge(option_data).with_indifferent_access
      else
        ticker = fallback_ticker
        symbol_data = underlying_symbol_data
      end

      [ ticker, symbol_data, option_data ]
    end

    # The ids of the stored trades among these that a sync must leave in place
    def protected_trade_ids(external_ids)
      # Without a linked account nothing is stored; the import below skips each row
      return Set.new if external_ids.empty? || account.nil?

      account.entries.trades.where(source: "snaptrade", external_id: external_ids)
        .select(&:protected_from_sync?).to_set(&:external_id)
    end

    # A leg imported before the one that cancels it arrived would otherwise
    # stay behind: a trade moving shares on its own, or, stored as cash while
    # the row carried some, cash the row no longer reports.
    def remove_cancelled_movement(external_id)
      entry = account.entries.find_by(external_id: external_id, source: "snaptrade")
      return if entry.nil? || entry.protected_from_sync?

      Rails.logger.info("SnaptradeAccount::ActivitiesProcessor - Removing share movement #{external_id}, cancelled by its counterpart")
      entry.destroy!
    end

    # The trade an earlier sync imported for a share movement whose row now
    # reports no units and no cash
    def remove_emptied_movement(external_id)
      entry = account.entries.trades.find_by(external_id: external_id, source: "snaptrade")
      return if entry.nil? || entry.protected_from_sync?

      Rails.logger.info("SnaptradeAccount::ActivitiesProcessor - Removing share movement #{external_id}, now reported with no units and no cash")
      entry.destroy!
    end

    def process_trade(data, activity_type, external_id)
      # Check `option_symbol` first: if present, this is an option contract trade.
      # Prioritizing `option_symbol` prevents brokerages like Robinhood (which populate
      # plain `symbol` with the underlying equity) from importing options as common stock.
      ticker, symbol_data, option_data = trade_ticker_and_symbol_data(data)

      # Must have a symbol for trades
      if ticker.blank?
        capture_skipped_trade("missing_symbol", "no symbol", external_id: external_id, activity_type: activity_type)
        return
      end

      # Resolve security
      security = resolve_security(ticker, symbol_data, account: account, account_provider_id: @snaptrade_account.account_provider&.id)
      unless security
        capture_skipped_trade("unresolved_security", "security could not be resolved",
                              external_id: external_id, activity_type: activity_type, ticker: ticker)
        return
      end

      # Parse trade values
      quantity = units(data)
      price = parse_decimal(data[:price]) || parse_decimal(data["price"])
      amount = parse_decimal(data[:amount]) || parse_decimal(data["amount"]) ||
               parse_decimal(data[:trade_value]) || parse_decimal(data["trade_value"])
      fee = (parse_decimal(data[:fee]) || parse_decimal(data["fee"]))&.abs

      if quantity.nil?
        capture_skipped_trade("missing_quantity", "no quantity",
                              external_id: external_id, activity_type: activity_type, ticker: ticker)
        return
      end

      rule = ACTIVITY_RULES[activity_type] || {}

      # Determine sign based on activity type (sell-side should be negative)
      quantity = signed_quantity(quantity, rule)

      # SnapTrade reports option `units` in contracts while quoting `price` per
      # underlying share. Normalize `price` to per-contract so `qty * price`
      # represents total contract value across all downstream consumers.
      multiplier = contract_multiplier(symbol_data, option_data)
      price *= multiplier if price

      case rule[:zero_amount]
      when :unconditional
        amount = BigDecimal("0.0")
        price = price.presence || BigDecimal("0.0")
      when :if_absent
        if amount&.nonzero?
          amount = quantity.negative? ? -amount.abs : amount.abs
        else
          amount = BigDecimal("0.0")
          price = price.presence || BigDecimal("0.0")
        end
      else
        amount = if amount&.nonzero?
          quantity.negative? ? -amount.abs : amount.abs
        elsif price
          # Same convention as a manually entered trade: the fee adds to a buy's
          # cost and comes out of a sell's proceeds.
          quantity * price + (fee || 0)
        end
      end

      if amount.nil?
        capture_skipped_trade("missing_amount", "no amount, and no price to derive it from",
                              external_id: external_id, activity_type: activity_type, ticker: ticker)
        return
      end

      if price.nil? && !quantity.zero?
        price = (amount - (fee || 0)) / quantity
        capture_debug_log(
          level: "info",
          message: "Derived missing price for trade #{external_id} from its amount and quantity",
          metadata: {
            activity_id: external_id,
            activity_type: activity_type,
            ticker: ticker,
            reason: "derived_price",
            quantity: quantity.to_s("F"),
            amount: amount.to_s("F"),
            fee: fee&.to_s("F"),
            derived_price: price.to_s("F")
          }.compact
        )
      end

      # Get the activity date
      activity_date = activity_date_for(data, rule, quantity)

      # Extract currency - handle both nested object and string
      currency_data = data[:currency] || data["currency"] || symbol_data[:currency] || symbol_data["currency"]
      currency = if currency_data.is_a?(Hash)
        currency_data.with_indifferent_access[:code]
      elsif currency_data.is_a?(String)
        currency_data
      else
        account.currency
      end

      description = data[:description] || data["description"] || "#{activity_type} #{ticker}"

      Rails.logger.info "SnaptradeAccount::ActivitiesProcessor - Importing trade: #{ticker} qty=#{quantity} price=#{price} amount=#{amount} fee=#{fee} date=#{activity_date}"

      return unless reclassify_entry_if_needed(external_id, "Trade")

      result = import_adapter.import_trade(
        external_id: external_id,
        security: security,
        quantity: quantity,
        price: price,
        amount: amount,
        fee: fee,
        currency: currency,
        date: activity_date,
        name: description,
        source: "snaptrade",
        activity_label: rule[:trade_label] || label_from_type(activity_type)
      )
      @trades_count += 1 if result

      # Recorded once, on first import: for these types the units are the only
      # sign that the row moves shares, so support can see which rows were read that way
      if rule[:category] == :share_movement && result&.previously_new_record?
        capture_debug_log(
          level: "info",
          message: "Imported #{activity_type} activity #{external_id} as a share movement of #{quantity.to_s('F')} #{ticker}",
          metadata: { activity_id: external_id, activity_type: activity_type, ticker: ticker, quantity: quantity.to_s("F"), reason: "share_movement" }
        )
      end
    end

    def process_cash_activity(data, activity_type, external_id)
      amount = cash_amount(data)
      return if amount.nil? || amount.zero?

      # Get the activity date
      activity_date = parse_date(data[:settlement_date]) || parse_date(data["settlement_date"]) ||
                      parse_date(data[:trade_date]) || parse_date(data["trade_date"]) || Date.current

      # Build description
      raw_symbol_data = data[:symbol] || data["symbol"] || {}
      symbol_data = raw_symbol_data.is_a?(Hash) ? raw_symbol_data.with_indifferent_access : {}
      symbol = symbol_data[:symbol] || symbol_data["symbol"] || symbol_data[:ticker]
      option_ticker, = option_ticker_and_data(data)
      symbol = option_ticker if option_ticker.present?
      description = data[:description] || data["description"] || build_description(activity_type, symbol)

      # Normalize amount sign for certain activity types
      if ACTIVITY_RULES.dig(activity_type, :cash_flow) == :card
        amount, description = normalize_card_activity(amount, description, activity_type)
      else
        amount = normalize_cash_amount(amount, activity_type)
      end

      # Extract currency - handle both nested object and string
      currency_data = data[:currency] || data["currency"]
      currency = if currency_data.is_a?(Hash)
        currency_data.with_indifferent_access[:code]
      elsif currency_data.is_a?(String)
        currency_data
      else
        account.currency
      end

      Rails.logger.info "SnaptradeAccount::ActivitiesProcessor - Importing cash activity: type=#{activity_type} amount=#{amount} date=#{activity_date}"

      return unless reclassify_entry_if_needed(external_id, "Transaction")

      result = import_adapter.import_transaction(
        external_id: external_id,
        amount: amount,
        currency: currency,
        date: activity_date,
        name: description,
        source: "snaptrade",
        kind: card_payment_kind(activity_type),
        investment_activity_label: label_from_type(activity_type)
      )
      @transactions_count += 1 if result
    end

    # A card PAYMENT is money arriving from another account. Unpaired, a
    # standard inflow would count as income; this is the kind the card leg of a
    # matched payment takes, so pairing it later changes nothing.
    def card_payment_kind(activity_type)
      "funds_movement" if activity_type&.upcase == "PAYMENT" && account.accountable_type == "CreditCard"
    end

    # The cash a row names: its amount, or its net amount when the amount is
    # missing or zero. Nil when it names none.
    def cash_amount(data)
      [ data[:amount], data["amount"], data[:net_amount], data["net_amount"] ]
        .map { |value| parse_decimal(value) }
        .find { |amount| amount&.nonzero? }
    end

    def reclassify_entry_if_needed(external_id, expected_type)
      return true if external_id.blank?

      existing = account.entries.find_by(external_id: external_id, source: "snaptrade")
      return true unless existing && existing.entryable_type != expected_type

      if existing.protected_from_sync?
        capture_debug_log(
          message: "Skipping reclassification of protected entry #{existing.id} (#{external_id})",
          metadata: { activity_id: external_id, reason: "protected" }
        )
        return false
      end

      Rails.logger.info("SnaptradeAccount::ActivitiesProcessor - Reclassifying activity #{external_id} from #{existing.entryable_type} to #{expected_type}")
      existing.destroy!
      true
    end

    def normalize_cash_amount(amount, activity_type)
      rule = ACTIVITY_RULES[activity_type] || {}

      case rule[:cash_flow]
      when :outflow
        amount.abs   # Money out should be positive in Sure
      when :inflow
        -amount.abs  # Money in should be negative in Sure
      when :invert
        # The type does not fix the direction (TRANSFER, or income/fee types that can
        # be reversed or credited), so the provider's sign is the directional signal.
        # SnapTrade signs amounts from the account's perspective (positive = money in,
        # negative = money out), the inverse of Sure's convention, so the sign is
        # flipped rather than passed through or replaced with abs: a debit-interest
        # charge stays money out and a fee rebate stays money in. Passing it through
        # would store a 401k contribution as a positive amount, which
        # Entry#classification reads as an expense and ReverseCalculator reads as a
        # value decrease (issue #2756).
        -amount
      else
        amount
      end
    end

    # Returns [ amount in Sure's convention (positive = money out), name ].
    #
    # Wealthsimple card rows name their direction in the description and are
    # signed from the account's side (a purchase is negative), so the sign is
    # taken from the description, and the name is the merchant without the
    # "CREDIT_CARD PURCHASE:" prefix. Older rows were a bare "CREDIT_CARD" with
    # a positive amount for every charge; those keep their sign. A bare
    # PREPAID_CARD (debit card on a cash account) is signed like the newer rows.
    def normalize_card_activity(amount, description, activity_type)
      match = CARD_DESCRIPTION.match(description.to_s.strip)

      if match
        signed = match[1] == "PURCHASE" ? amount.abs : -amount.abs
        [ signed, match[2].to_s.strip.presence || description ]
      elsif activity_type == "PREPAID_CARD"
        [ -amount, description ]
      else
        [ amount, description ]
      end
    end

    # Wealthsimple sends some card charges twice, under two SnapTrade ids:
    # - a pending copy, whose merchant name is cut short and padded with zeros
    #   and a code ("Turkish Airl00000005Ydmbv"), and the posted copy
    #   ("Turkish Airlines") on the same day for the same amount,
    # - an older bare "CREDIT_CARD" row and the same purchase re-sent in the
    #   "CREDIT_CARD PURCHASE: <merchant>" format.
    # Each copy would import as its own charge. Only these two shapes are
    # merged: two rows with the same merchant, amount and day can be two real
    # charges (parking, transit), so they are left alone. Nothing is deleted;
    # the extra row is skipped. When one copy is already imported it is the one
    # kept, otherwise the posted / merchant-named copy is kept.
    def dedupe_card_activities(activities)
      return activities if activities.blank? || account.nil?

      rows = activities.grep(Hash).map(&:with_indifferent_access).select do |row|
        row[:type].to_s.upcase == "CREDIT_CARD" && row[:id].present? && cash_amount(row).present? && card_row_date(row).present?
      end
      return activities if rows.size < 2

      imported = account.entries.where(external_id: rows.map { |row| row[:id].to_s }, source: "snaptrade").pluck(:external_id).to_set
      drop_ids = Set.new

      # Every copy of one charge ends up in one group; exactly one row per group is imported.
      card_duplicate_groups(rows).each do |group|
        keeper = group.min_by { |row| [ imported.include?(row[:id].to_s) ? 0 : 1, card_copy_rank(row), row[:id].to_s ] }
        group.each { |row| drop_ids << row[:id].to_s unless row.equal?(keeper) }
      end

      drop_ids.merge(card_twin_drop_ids(rows.reject { |row| drop_ids.include?(row[:id].to_s) }, imported))

      return activities if drop_ids.empty?

      activities.reject { |activity| activity.is_a?(Hash) && drop_ids.include?(activity.with_indifferent_access[:id].to_s) }
    end

    # Wealthsimple (through SnapTrade) sends some card charges twice: two
    # merchant-format rows under two activity ids that agree on description,
    # amount, currency and on the trade and settlement timestamps to the second
    # (#6366). Two real charges at one merchant on one day still differ in their
    # time of day, so only rows whose timestamps carry a time and match exactly
    # are taken as copies. Rows with date-only timestamps are left alone, as is
    # anything that differs. One row per group is kept, an already imported one
    # first; nothing is deleted.
    def card_twin_drop_ids(rows, imported)
      rows.select { |row| CARD_DESCRIPTION.match?(row[:description].to_s.strip) }
          .group_by { |row| card_twin_key(row) }
          .flat_map do |key, group|
            next [] if key.nil? || group.size < 2

            keeper = group.min_by { |row| [ imported.include?(row[:id].to_s) ? 0 : 1, row[:id].to_s ] }
            group.reject { |row| row.equal?(keeper) }.map { |row| row[:id].to_s }
          end
    end

    # Nil unless both timestamps carry a time of day, so a feed that only sends
    # dates never has rows merged.
    def card_twin_key(row)
      trade = card_twin_time(row[:trade_date])
      settlement = card_twin_time(row[:settlement_date].presence || row[:trade_date])
      return nil unless trade && settlement

      [ row[:description].to_s.strip, cash_amount(row), card_twin_currency(row), trade, settlement ]
    end

    # The currency the cash import uses for the row: its own code, else the account's.
    def card_twin_currency(row)
      currency = row[:currency]
      code = currency.is_a?(Hash) ? currency.with_indifferent_access[:code] : currency
      (code.presence || account.currency).to_s.upcase
    end

    def card_twin_time(value)
      text = value.to_s
      return nil unless text.match?(/T\d{2}:\d{2}/)

      time = Time.iso8601(text)
      time.utc.strftime("%H:%M:%S") == "00:00:00" ? nil : time.utc
    rescue ArgumentError
      nil
    end

    # A partly filled order can arrive as one row per fill, each repeating the
    # whole order's units and amount, once in full and once rounded or
    # truncated. Imported as given, the account holds the order twice. Rows
    # are one order only when type, symbol, exchange, trade time, price and
    # amount all match and the shorter units are the full units cut to their
    # precision; identical units are left alone, since two equal orders can
    # share all of these. The full-precision row is imported, unless the user
    # protected a stored copy, which is then kept instead. Returns the rows to
    # import and which stored copy each dropped row should give way to.
    def dedupe_split_fills(activities)
      return [ activities, {} ] if activities.blank? || account.nil?

      rows = activities.grep(Hash).map(&:with_indifferent_access).select do |row|
        %w[BUY SELL].include?(row[:type].to_s.upcase) && row[:id].present? && split_fill_time(row) &&
          units(row)&.nonzero? && cash_amount(row).present?
      end
      return [ activities, {} ] if rows.size < 2

      stored = account.entries.trades.where(external_id: rows.map { |row| row[:id].to_s }, source: "snaptrade").index_by(&:external_id)
      replaced_by = {}

      rows.group_by { |row| split_fill_key(row) }.each_value do |group|
        full = group.max_by { |row| [ split_fill_precision(row), row[:id].to_s ] }
        copies = group.select { |row| split_fill_copy?(row, of: full) }
        next if copies.empty?

        members = [ full, *copies ]
        protected_rows = members.select { |row| stored[row[:id].to_s]&.protected_from_sync? }
        keeper = protected_rows.first || full
        (members - protected_rows - [ keeper ]).each { |row| replaced_by[row[:id].to_s] = keeper[:id].to_s }
      end
      return [ activities, {} ] if replaced_by.empty?

      kept = activities.reject { |activity| activity.is_a?(Hash) && replaced_by.key?(activity.with_indifferent_access[:id].to_s) }
      [ kept, replaced_by ]
    end

    # Run after the import, so a stored copy goes only once the row that
    # replaces it is in the account, and not while that row failed to import
    # this run, as it may then hold stale data. A sale that named the copy as
    # the lot it sold from names the replacement instead. A replacement stored
    # after the copy takes its created_at, so a same-day replay keeps the
    # copy's place: a purchase still books ahead of a sale that named it, and
    # a sale still disposes ahead of a same-day sale stored after the copy. A
    # sale that names its lot keeps its own created_at, as an earlier one could
    # replay ahead of that lot.
    def remove_split_fill_copies(replaced_by)
      return if replaced_by.empty?

      keeper_entry_ids = account.entries.trades.where(external_id: replaced_by.values, source: "snaptrade").pluck(:external_id, :id).to_h
      account.entries.trades.where(external_id: replaced_by.keys, source: "snaptrade").find_each do |entry|
        kept_id = replaced_by[entry.external_id]
        next if entry.protected_from_sync? || !keeper_entry_ids.key?(kept_id) || @failed_activity_ids.include?(kept_id)

        # Explicit transaction + lock!, not with_lock: Entry#transaction is the
        # Transaction entryable accessor. The lock re-reads the row, so an edit
        # made since it was loaded keeps it.
        removed = Entry.transaction do
          entry.lock!
          unless entry.protected_from_sync?
            Trade.where(lot_source_entry_id: entry.id).update_all(lot_source_entry_id: keeper_entry_ids[kept_id])
            if entry.entryable.qty.positive? || Entry.find(keeper_entry_ids[kept_id]).entryable.lot_source_entry_id.nil?
              Entry.where(id: keeper_entry_ids[kept_id]).where("created_at > ?", entry.created_at).update_all(created_at: entry.created_at)
            end
            entry.destroy!
          end
        end
        next unless removed

        capture_debug_log(
          level: "info",
          message: "Removed trade #{entry.external_id}, a repeat of fill #{kept_id} of the same order",
          metadata: { activity_id: entry.external_id, kept_activity_id: kept_id, reason: "split_fill_copy" }
        )
      rescue => e
        @failed_count += 1
        capture_debug_log(
          category: "provider_sync_error",
          level: "error",
          message: "Failed to remove trade #{entry.external_id}, a repeat of fill #{kept_id}: #{e.message}",
          metadata: {
            activity_id: entry.external_id,
            kept_activity_id: kept_id,
            error_class: e.class.name,
            backtrace: e.backtrace&.first(5)
          }
        )
      end
    end

    def split_fill_key(row)
      ticker, symbol_data = trade_ticker_and_symbol_data(row)
      # One ticker on two exchanges can be two securities
      [ row[:type].to_s.upcase, ticker, extract_exchange(symbol_data).to_s.upcase.presence, split_fill_time(row), parse_decimal(row[:price]), cash_amount(row) ]
    end

    def split_fill_time(row)
      Time.iso8601(row[:trade_date].to_s)
    rescue ArgumentError
      nil
    end

    def split_fill_precision(row)
      fraction = units(row).to_s("F").split(".").last
      fraction == "0" ? 0 : fraction.length
    end

    def split_fill_copy?(row, of:)
      return false if row.equal?(of) || units(row) == units(of)

      digits = split_fill_precision(row)
      [ units(of).round(digits), units(of).truncate(digits) ].include?(units(row))
    end

    # Groups of rows that are copies of one charge: a posted purchase with its
    # pending copies and with a bare row for the same purchase.
    def card_duplicate_groups(rows)
      purchases = rows.filter_map do |row|
        match = CARD_DESCRIPTION.match(row[:description].to_s.strip)
        [ row, match[2].to_s ] if match && match[1] == "PURCHASE"
      end
      posted = purchases.reject { |_, merchant| pending_card_merchant(merchant) }

      groups = {}
      claimed = Set.new
      join = lambda do |extra, candidates|
        keeper = candidates.find { |row| !claimed.include?([ extra[:_copy], row[:id].to_s ]) }
        return unless keeper

        claimed << [ extra[:_copy], keeper[:id].to_s ]
        (groups[keeper[:id].to_s] ||= [ keeper ]) << extra
      end

      purchases.each do |row, merchant|
        prefix = pending_card_merchant(merchant)
        next unless prefix

        row[:_copy] = :pending
        join.call(row, posted.filter_map do |other, other_merchant|
          other if same_card_charge?(row, other) && card_merchant_key(other_merchant).start_with?(prefix)
        end)
      end

      rows.each do |row|
        next unless row[:description].to_s.strip.upcase == "CREDIT_CARD"

        row[:_copy] = :bare
        join.call(row, posted.filter_map { |other, _| other if same_card_charge?(row, other, absolute: true) })
      end

      groups.values
    end

    # Which copy to keep when none is imported yet: posted, then pending, then bare.
    def card_copy_rank(row)
      { nil => 0, pending: 1, bare: 2 }.fetch(row[:_copy], 0)
    end

    # The merchant name a pending copy was cut down to, or nil when the name is
    # not in the pending shape (name, then a run of zeros and a short code).
    def pending_card_merchant(merchant)
      match = card_merchant_key(merchant).match(/\A([a-z][a-z0-9]{3,}?)0{4,}[a-z0-9]{0,12}\z/)
      match && match[1]
    end

    def card_merchant_key(merchant)
      merchant.to_s.downcase.gsub(/[^a-z0-9]/, "")
    end

    def same_card_charge?(row, other, absolute: false)
      return false if row[:id].to_s == other[:id].to_s || card_row_date(row) != card_row_date(other)

      a = cash_amount(row)
      b = cash_amount(other)
      absolute ? a.abs == b.abs : a == b
    end

    def card_row_date(row)
      (row[:trade_date].presence || row[:settlement_date]).to_s[0, 10].presence
    end

    def build_description(activity_type, symbol)
      type_label = label_from_type(activity_type)
      if symbol.present?
        "#{type_label} - #{symbol}"
      else
        type_label
      end
    end

    def label_from_type(activity_type)
      normalized_type = activity_type&.upcase
      label = SNAPTRADE_TYPE_TO_LABEL[normalized_type]

      if label.nil? && normalized_type.present?
        # Record unmapped activity types for visibility - helps identify new types to add
        capture_debug_log(
          message: "Unmapped activity type '#{normalized_type}'. Consider adding to SNAPTRADE_TYPE_TO_LABEL mapping.",
          metadata: { activity_type: normalized_type }
        )
      end

      label || "Other"
    end

    def option_ticker_and_data(data)
      raw_option_symbol = data["option_symbol"] || data[:option_symbol]
      return [ nil, nil ] unless raw_option_symbol.is_a?(Hash)

      option_symbol_data = raw_option_symbol.with_indifferent_access
      ticker = option_symbol_data[:ticker]
      return [ nil, nil ] if ticker.blank?

      [ ticker, option_symbol_data ]
    end
end
