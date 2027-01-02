# frozen_string_literal: true

class OpenfeedAccount::LoanDetailsProcessor
  include OpenfeedAccount::DataHelpers

  RATE_TYPES = { "FIXED" => "fixed", "VARIABLE" => "variable" }.freeze

  # Rates the CDR adds to or takes off a base rate, so none is a loan's rate by itself
  # https://consumerdatastandardsaustralia.github.io/standards/#tocSproductlendingratetypedoc
  ADJUSTMENT_RATE_TYPES = %w[BUNDLE_DISCOUNT_FIXED BUNDLE_DISCOUNT_VARIABLE DISCOUNT INTRODUCTORY PENALTY].freeze

  # Above this, a value under 1 is more likely a percentage than a fraction, so neither is assumed
  MAX_RATE_FROM_FRACTION = 30

  attr_reader :openfeed_account, :as_of

  def initialize(openfeed_account, as_of:)
    @openfeed_account = openfeed_account
    @as_of = as_of
  end

  def process
    return unless loan && details_fetched_this_sync?

    loan.with_schedule_lock do
      fill_terms
      apply_rate
    end
  rescue => e
    capture("Failed to process openfeed loan details", error_class: e.class.name)
  end

  private

    def loan
      account = openfeed_account.current_account
      account.accountable if account&.accountable_type == "Loan"
    end

    # A failed fetch leaves the previous sync's details stored, and writing those
    # could undo a correction the user has made since.
    def details_fetched_this_sync?
      fetched_at = openfeed_account.account_details_fetched_at
      fetched_at.present? && openfeed_account.openfeed_item.local_date(fetched_at) == as_of
    end

    def details
      openfeed_account.raw_account_details_payload || {}
    end

    def fill_terms
      reported = details["loan"]
      return unless reported.is_a?(Hash)

      start_date = parse_date(reported["originalStartDate"])
      start_date = nil if start_date&.after?(as_of)
      amount = parse_decimal(reported["originalLoanAmount"])

      terms = {
        start_date: start_date,
        initial_balance: (amount if amount&.positive?),
        term_months: whole_months(loan.start_date || start_date, parse_date(reported["loanEndDate"]))
      }
      write(terms.compact.select { |name, _| loan[name].blank? })
    end

    def whole_months(from, to)
      return if from.nil? || to.nil?

      months = (to.year - from.year) * 12 + to.month - from.month
      months -= 1 if from + months.months > to
      months if months.between?(1, Loan::Simulator::MAX_PERIODS)
    end

    def apply_rate
      entry = lending_rate
      rate = percentage(entry["rate"]) if entry
      return if rate.nil?

      rate_type = RATE_TYPES[entry["rateType"]]
      write(rate_type: rate_type) if rate_type && loan.rate_type.blank?

      if loan.variable_rate_type?
        write(loan.variable_rate_update_for(rate, as_of: as_of))
      elsif loan.interest_rate.blank?
        write(interest_rate: rate)
      end
    end

    # Several entries, or one with tiers, are the bank's price list rather than this loan's rate
    def lending_rate
      rates = details["lendingRates"]
      return unless rates.is_a?(Array) && rates.size == 1

      entry = rates.first
      entry if entry.is_a?(Hash) && entry["tiers"].blank? && !entry["rateType"].in?(ADJUSTMENT_RATE_TYPES)
    end

    # openfeed documents a percentage ("4.50") but banks send fractions ("0.066")
    def percentage(value)
      rate = parse_decimal(value)
      return if rate.nil?

      if rate < 1
        rate *= 100
        return if rate > MAX_RATE_FROM_FRACTION
      end
      rate.round(3) if rate.between?(0, Loan::MAX_INTEREST_RATE)
    end

    def write(attrs)
      return if attrs.blank?

      refusal = loan.enrich_attributes_unless_refused(attrs, source: "openfeed")
      return if refusal.nil?

      capture("openfeed loan details refused by the loan",
              loan_id: loan.id, attributes: attrs.keys.map(&:to_s), errors: refusal)
    end

    def capture(message, **metadata)
      openfeed_account.openfeed_item.capture_debug_log(message, level: "warn", source: self.class.name,
                                                       openfeed_account: openfeed_account, **metadata)
    end
end
