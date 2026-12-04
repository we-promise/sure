require 'date'
require 'bigdecimal'
module Zakat
  module FoundationContract
    MADHHABS = %w[hanafi shafii maliki hanbali].freeze
    def self.decimal(value)
      raise ArgumentError unless value.is_a?(String) || value.is_a?(Integer) || value.is_a?(BigDecimal)
      n = BigDecimal(value.to_s)
      raise ArgumentError unless n.finite?
      n
    end
    def self.currency(value)
      raise ArgumentError unless value.is_a?(String) && /\A[A-Z]{3}\z/.match?(value)
      value
    end
    def self.date(value)
      raise ArgumentError unless value.instance_of?(Date)
      value
    end
    def self.settings(madhhab:, base_currency:, assessment_date:, rules_version:, nisab_basis:, country: nil)
      raise ArgumentError unless MADHHABS.include?(madhhab) && %w[gold silver].include?(nisab_basis)
      raise ArgumentError unless rules_version.is_a?(String) && /\A[\w.-]{1,40}\z/.match?(rules_version)
      raise ArgumentError unless country.nil? || (country.is_a?(String) && /\A[A-Z]{2}\z/.match?(country))
      {madhhab: madhhab, base_currency: currency(base_currency), assessment_date: date(assessment_date), rules_version: rules_version, nisab_basis: nisab_basis, country: country}.freeze
    end
  end
end
