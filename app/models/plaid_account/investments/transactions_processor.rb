class PlaidAccount::Investments::TransactionsProcessor
  SecurityNotFoundError = Class.new(StandardError)

  # Map Plaid investment transaction types to activity labels
  # All values must be valid Transaction::ACTIVITY_LABELS
  PLAID_TYPE_TO_LABEL = {
    "buy" => "Buy",
    "sell" => "Sell",
    "cancel" => "Other",
    "fee" => "Fee",
    "transfer" => "Transfer",
    "dividend" => "Dividend",
    "interest" => "Interest",
    "contribution" => "Contribution",
    "withdrawal" => "Withdrawal",
    "dividend reinvestment" => "Reinvestment",
    "spin off" => "Other",
    "split" => "Other"
  }.freeze

  # Plaid reports dividends, reinvestments and interest as subtypes of a broader
  # type (a cash dividend is type "cash"), so these are checked before the type.
  # Keyed by type because the same subtypes appear under other types where the
  # type's label is right: "fee" with subtype "interest" can be margin interest
  # charged, and "buy" with subtype "contribution" is still a buy. Those types
  # have no entry here and fall back to PLAID_TYPE_TO_LABEL. Any other "cash"
  # subtype gets no label, so the adapter labels it from its name; a cash
  # contribution or withdrawal stays Other, since its name ("401k
  # contribution") would label it a Contribution.
  PLAID_SUBTYPE_TO_LABEL = {
    "cash" => {
      "dividend" => "Dividend",
      "qualified dividend" => "Dividend",
      "non-qualified dividend" => "Dividend",
      # A fund's capital-gain distribution is income paid in cash, as a dividend is.
      "long-term capital gain" => "Dividend",
      "short-term capital gain" => "Dividend",
      "interest" => "Interest",
      "contribution" => "Other",
      "withdrawal" => "Other"
    },
    "buy" => {
      "dividend reinvestment" => "Reinvestment"
    }
  }.freeze

  PERCENT_OF_PAR_TOLERANCE = BigDecimal("0.1")

  def initialize(plaid_account, security_resolver:)
    @plaid_account = plaid_account
    @security_resolver = security_resolver
  end

  def process
    transactions.each do |transaction|
      if cash_transaction?(transaction)
        find_or_create_cash_entry(transaction)
      else
        find_or_create_trade_entry(transaction)
      end
    end
  end

  private
    attr_reader :plaid_account, :security_resolver

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def account
      plaid_account.current_account
    end

    def cash_transaction?(transaction)
      %w[cash fee transfer contribution withdrawal].include?(transaction["type"])
    end

    def find_or_create_trade_entry(transaction)
      resolved_security_result = security_resolver.resolve(plaid_security_id: transaction["security_id"])

      unless resolved_security_result.security.present?
        Sentry.capture_exception(SecurityNotFoundError.new("Could not find security for plaid trade")) do |scope|
          scope.set_tags(plaid_account_id: plaid_account.id)
        end

        return # We can't process a non-cash transaction without a security
      end

      external_id = transaction["investment_transaction_id"]
      return if external_id.blank?

      quantity = derived_qty(transaction)
      price = trade_price(transaction)

      import_adapter.import_trade(
        external_id: external_id,
        security: resolved_security_result.security,
        quantity: quantity,
        price: price,
        amount: trade_cash_impact(transaction, quantity, price),
        currency: transaction["iso_currency_code"],
        date: transaction["date"],
        name: transaction["name"],
        source: "plaid",
        activity_label: label_from_plaid_type(transaction)
      )
    end

    def find_or_create_cash_entry(transaction)
      external_id = transaction["investment_transaction_id"]
      return if external_id.blank?

      import_adapter.import_transaction(
        external_id: external_id,
        amount: transaction["amount"],
        currency: transaction["iso_currency_code"],
        date: transaction["date"],
        name: transaction["name"],
        source: "plaid",
        investment_activity_label: label_from_plaid_type(transaction)
      )
    end

    def label_from_plaid_type(transaction)
      plaid_type = transaction["type"]&.downcase
      subtype_label = PLAID_SUBTYPE_TO_LABEL.dig(plaid_type, transaction["subtype"]&.downcase)
      return subtype_label if subtype_label
      return unmapped_cash_label(transaction) if plaid_type == "cash"

      PLAID_TYPE_TO_LABEL[plaid_type] || "Other"
    end

    # Left unlabelled so the adapter can label it from the name, except where
    # that name reads as a contribution: Plaid sorts contributions into their
    # own subtype, so a 401k-style name under any other cash subtype, such as
    # a distribution, is not one.
    def unmapped_cash_label(transaction)
      "Other" if import_adapter.detect_activity_label(transaction["name"], transaction["amount"]) == "Contribution"
    end

    def transactions
      plaid_account.raw_holdings_payload&.dig("transactions") || []
    end

    # Institutions quote some fixed income trades as a percent of par, so
    # quantity * price comes out 100x the cash amount. Plaid's amount can
    # include fees and accrued interest, so it isn't used as the price
    # directly; the price is only rescaled when the gap is close to 100x.
    def trade_price(transaction)
      price = transaction["price"].to_d
      quantity = transaction["quantity"].to_d.abs
      cash = transaction["amount"].to_d.abs
      return transaction["price"] if price.zero? || quantity.zero? || cash.zero?

      ratio = quantity * price.abs / cash
      (ratio / 100 - 1).abs <= PERCENT_OF_PAR_TOLERANCE ? price / 100 : transaction["price"]
    end

    # Plaid's amount is the cash that moved, including fees and accrued
    # interest. Its sign follows the derived quantity because Plaid's signage
    # is unreliable.
    def trade_cash_impact(transaction, quantity, price)
      cash = transaction["amount"].to_d.abs
      return quantity * price if cash.zero?

      quantity.negative? ? -cash : cash
    end

    # Plaid unfortunately returns incorrect signage on some `quantity` values. They claim all "sell" transactions
    # are negative signage, but we have found multiple instances of production data where this is not the case.
    #
    # This method attempts to use several Plaid data points to derive the true quantity with the correct signage.
    def derived_qty(transaction)
      reported_qty = transaction["quantity"]
      abs_qty = reported_qty.abs

      if transaction["type"] == "sell" || transaction["amount"] < 0
        -abs_qty
      elsif transaction["type"] == "buy" || transaction["amount"] > 0
        abs_qty
      else
        reported_qty
      end
    end
end
