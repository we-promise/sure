require_relative 'foundation_contract'
module Zakat
  module FoundationServices
    class Incomplete < StandardError; end
    # Scope must be built by the authenticated server, never from request IDs alone.
    def self.read_account(scope:, account_id:)
      scope.find(account_id)
    end
    def self.owned_amount(balance:, percentage:)
      p = FoundationContract.decimal(percentage)
      raise ArgumentError unless p.between?(0, 100)
      FoundationContract.decimal(balance) * p / 100
    end
    def self.balance_on(records:, date:, currency:)
      FoundationContract.date(date)
      FoundationContract.currency(currency)
      matches = records.select { |r| r.fetch(:date) == date && r.fetch(:currency) == currency }
      raise Incomplete, 'Missing or ambiguous balance' unless matches.size == 1
      FoundationContract.decimal(matches.first.fetch(:amount))
    end
    def self.nisab_on(records:, date:, currency:, basis:)
      FoundationContract.date(date)
      FoundationContract.currency(currency)
      raise ArgumentError unless %w[gold silver].include?(basis)
      matches = records.select { |r| r.fetch(:currency) == currency && r.fetch(:basis) == basis && r.fetch(:effective_from) <= date && (r[:effective_to].nil? || date <= r[:effective_to]) && r[:verified] == true && !r.fetch(:source).to_s.strip.empty? }
      raise Incomplete, 'Missing or ambiguous verified nisab' unless matches.size == 1
      n = FoundationContract.decimal(matches.first.fetch(:amount))
      raise Incomplete unless n.positive?
      n
    end
    def self.rules_for(registry:, madhhab:, version:)
      raise ArgumentError unless FoundationContract::MADHHABS.include?(madhhab)
      rules = registry[[madhhab, version]]
      raise Incomplete, 'Unverified rule set' unless rules && rules[:verified] == true
      rules
    end
    def self.classify(asset_type:, rules:)
      raise Incomplete unless rules[:verified] == true
      result = rules.fetch(:asset_rules, {}).fetch(asset_type, 'unsupported')
      raise ArgumentError unless %w[included excluded requires_information unsupported].include?(result)
      result
    end
  end
end
