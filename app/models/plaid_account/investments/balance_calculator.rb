# Plaid Investment balances have a ton of edge cases.  This processor is responsible
# for deriving "brokerage cash" vs. "total value" based on Plaid's reported balances and holdings.
class PlaidAccount::Investments::BalanceCalculator
  NegativeCashBalanceError = Class.new(StandardError)
  NegativeTotalValueError = Class.new(StandardError)

  # Holdings values arrive as JSON floats, so compare to the cent instead of exactly.
  CASH_ONLY_TOLERANCE = BigDecimal("0.01")

  def initialize(plaid_account, security_resolver:)
    @plaid_account = plaid_account
    @security_resolver = security_resolver
  end

  def balance
    total_value = total_investment_account_value

    if total_value.negative?
      Sentry.capture_exception(
        NegativeTotalValueError.new("Total value is negative for plaid investment account"),
        level: :warning
      )
    end

    total_value
  end

  # Plaid considers "brokerage cash" and "cash equivalent holdings" to all be part of "cash balance"
  #
  # Internally, we DO NOT.  Sure clearly distinguishes between "brokerage cash" vs. "holdings (i.e. invested cash)"
  # For this reason, we must manually calculate the cash balance based on "total value" and "holdings value"
  # See PlaidAccount::Investments::SecurityResolver for more details.
  def cash_balance
    cash_balance = calculate_investment_brokerage_cash

    if cash_balance.negative?
      Sentry.capture_exception(
        NegativeCashBalanceError.new("Cash balance is negative for plaid investment account"),
        level: :warning
      )
    end

    cash_balance
  end

  private
    attr_reader :plaid_account, :security_resolver

    def holdings
      plaid_account.raw_holdings_payload&.dig("holdings") || []
    end

    def calculate_investment_brokerage_cash
      total_investment_account_value - true_holdings_value
    end

    # This is our source of truth.  We assume Plaid's `current_balance` reporting is 100% accurate
    # Plaid guarantees `current_balance` AND/OR `available_balance` is always present, and based on the docs,
    # `current_balance` should represent "total account value".
    #
    # Some institutions report only the uninvested cash there. The tell is a reported balance equal to
    # the `CUR:USD` brokerage cash holding while other holdings have value: a real total would include
    # those holdings too. In that case the total is the reported cash plus the true holdings value.
    # Holdings priced in another currency are left alone: adding them would need a conversion.
    def total_investment_account_value
      reported = plaid_account.current_balance || plaid_account.available_balance
      return reported unless cash_only_balance?(reported)

      reported + true_holdings_value
    end

    def cash_only_balance?(reported)
      return false if reported.nil?

      cash = brokerage_cash_holdings_value
      return false unless cash.positive? && true_holdings_value.positive?
      return false unless holdings_in_account_currency?

      gap_to_cash = (reported.to_d - cash).abs
      gap_to_total = (reported.to_d - (cash + true_holdings_value)).abs

      # A report within the tolerance of both figures (holdings worth a cent or less)
      # is taken as a total unless it sits strictly closer to the cash alone.
      gap_to_cash <= CASH_ONLY_TOLERANCE && gap_to_cash < gap_to_total
    end

    def holdings_in_account_currency?
      partitioned_holdings.last.all? do |h|
        h["unofficial_currency_code"].blank? &&
          (h["iso_currency_code"].blank? || h["iso_currency_code"] == plaid_account.currency)
      end
    end

    def brokerage_cash_holdings_value
      partitioned_holdings.first.sum { |h| h["quantity"].to_d * h["institution_price"].to_d }
    end

    # Plaid holdings summed up, LESS "brokerage cash" holdings (that we've manually identified)
    def true_holdings_value
      # True holdings are holdings *less* Plaid's "pseudo-securities" (e.g. `CUR:USD` brokerage cash "holding")
      partitioned_holdings.last.sum { |h| h["quantity"].to_d * h["institution_price"].to_d }
    end

    def partitioned_holdings
      @partitioned_holdings ||= holdings.partition do |h|
        security_resolver.resolve(plaid_security_id: h["security_id"]).brokerage_cash?
      end
    end
end
