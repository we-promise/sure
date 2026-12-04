require_relative "../../models/zakat/foundation_services"
require_relative "../../models/zakat/currency_converter"
require_relative "rule_classifier"
require_relative "nisab_calculator"
require_relative "hawl_calculator"

module Zakat
  class Calculator
    def initialize(calendar:, rules: Rules::Shafii.new, converter: CurrencyConverter.new, aggregation_policy: nil)
      @rules = rules
      @classifier = RuleClassifier.new(rules: rules)
      @converter = converter
      @hawl = HawlCalculator.new(rules: rules, calendar: calendar)
      @aggregation = aggregation_policy
    end

    # Inputs come from server-side adapters. History includes the valuation day.
    def call(assets:, date:, currency:, threshold:, history: [], history_starts_at_crossing: false)
      FoundationContract.date(date)
      raise ArgumentError unless CurrencyConverter::MINOR_UNITS.key?(currency)
      ids = assets.map { |a| a.fetch(:id).to_s }
      raise ArgumentError, "Missing or duplicate account" if ids.include?("") || ids.uniq != ids

      items = assets.map { |asset| classify(asset, currency, date) }
      reasons = items.select { |i| i[:classification] == "unresolved" }.map { |i| i[:reason_code] }
      reasons << "missing_accounts" if assets.empty?
      result = { madhhab: @rules.class::KEY, rule_version: @rules.class::VERSION, currency: currency,
        date: date, zakat_rate: @rules.rate, debt_deduction: BigDecimal("0"), items: items,
        status: "needs_review", reasons: reasons.uniq, zakat_due: nil, due_unrounded: nil,
        estimated_zakat: nil, hawl_completed: nil, nisab_met: nil, zakatable_wealth: nil, nisab: nil }
      return result if reasons.any?

      total = items.sum(BigDecimal("0")) { |i| i.fetch(:attributed_amount, 0) }
      result[:zakatable_wealth] = total
      return review(result, "missing_nisab") unless threshold
      amount, evidence = valuation(threshold, currency, date)
      result.merge!(nisab: amount, nisab_evidence: evidence, nisab_met: total >= amount)
      raw = total >= amount ? total * @rules.rate : BigDecimal("0")
      result[:estimated_zakat] = rounded(raw, currency)
      return review(result, "transfer_requires_review") if history.any? { |day| day.acquisition == :uncertain_transfer }
      if total < amount
        return finish(result, "below_nisab", BigDecimal("0"))
      end

      last = history.last
      return review(result, "incomplete_daily_history") unless last
      unless last.date == date && decimal(last.wealth) == total && decimal(last.nisab) == amount
        return review(result, "history_mismatch")
      end
      hawl = @hawl.calculate(history: history, as_of: date, history_starts_at_crossing: history_starts_at_crossing)
      result.merge!(hawl_start: hawl.start_date, due_date: hawl.due_date,
        calendar: hawl.calendar_evidence&.map(&:to_h))
      return review(result, hawl.reason.to_s) if hawl.status == :needs_review
      return review(result, "past_due_valuation_required") if hawl.due_date && date > hawl.due_date

      finish(result, hawl.status.to_s, hawl.status == :completed ? raw : BigDecimal("0"))
    rescue CurrencyConverter::MissingRate
      review(result, "missing_exchange_rate")
    end

    private
      def valuation(row, currency, date)
        raise ArgumentError unless CurrencyConverter::MINOR_UNITS.key?(row[:currency])
        if row[:unit] == "price_per_gram" && row[:observed_on] == date
          quote = NisabCalculator::GoldQuote.new(price_per_gram: row[:amount], date: date,
            currency: row[:currency], source: row[:source_ref])
          value = NisabCalculator.new(rules: @rules, converter: @converter).calculate(quote: quote, currency: currency, date: date)
          return [ value.amount, row.merge(grams: value.gold_grams, fx: value.fx.evidence) ]
        end
        unless row[:unit] == "published_threshold" && decimal(row[:amount])&.positive? && !row[:source_ref].to_s.strip.empty?
          raise ArgumentError, "Invalid verified threshold"
        end
        fx = @converter.convert(amount: row[:amount], from: row[:currency], to: currency, date: date, purpose: :nisab_valuation)
        [ fx.amount, row.merge(fx: fx.evidence) ]
      end

      def classify(asset, currency, date)
        kind = asset[:kind].to_s
        item = { account_id: asset[:id], asset_key: asset[:id].to_s, classification: "unresolved",
          evidence: { kind: kind, source: asset[:evidence], personal_use: asset[:permissible_personal_use] } }
        return item.merge(reason_code: asset[:problem]) if asset[:problem]
        status = @classifier.call(kind: kind, permissible_personal_use: asset[:permissible_personal_use])[:status]
        case status
        when :exempt, :not_deductible
          return item.merge(classification: "excluded", reason_code: status.to_s)
        when :zakatable
          share = decimal(asset[:fraction])
          return item.merge(reason_code: "unknown_ownership") unless share&.between?(0, 1)
          return item.merge(classification: "excluded", reason_code: "not_owned") if share.zero?
        else
          return item.merge(reason_code: "needs_review")
        end
        balance = decimal(asset[:balance])
        return item.merge(reason_code: "invalid_balance") unless balance && !balance.negative?
        return item.merge(reason_code: "unsupported_currency") unless CurrencyConverter::MINOR_UNITS.key?(asset[:currency])
        item.merge!(source_balance: balance, source_currency: asset[:currency], ownership_fraction: share)
        fx = @converter.convert(amount: FoundationServices.owned_amount(balance: balance, percentage: share * 100), from: asset[:currency], to: currency,
          date: date, purpose: :aggregation, aggregation_policy: @aggregation)
        item.merge(classification: "included", reason_code: "zakatable", attributed_amount: fx.amount,
          fx_rate: fx.rate, fx_date: date, fx_source: fx.source, evidence: item[:evidence].merge(fx: fx.evidence))
      rescue CurrencyConverter::MissingRate
        item.merge(reason_code: "missing_exchange_rate")
      rescue CurrencyConverter::AggregationPolicyRequired
        item.merge(reason_code: "aggregation_policy_required")
      end

      def decimal(value)
        FoundationContract.decimal(value)
      rescue ArgumentError
        nil
      end

      def rounded(amount, currency)
        @converter.rounded_amount(amount: amount, currency: currency, rounding: :half_up)
      end

      def review(result, reason)
        result.merge(reasons: [ reason ])
      end

      def finish(result, status, raw)
        result.merge(status: status, hawl_completed: status == "completed",
          due_unrounded: raw, zakat_due: rounded(raw, result[:currency]))
      end
  end
end
