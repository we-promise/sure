require "digest"
require 'bigdecimal'
require_relative 'base'
module Zakat
  module Rules
    class Shafii < Base
      KEY = "shafii".freeze
      def self.artifact_digest = Digest::SHA256.file(__FILE__).hexdigest
      VERSION = '0.1.0-draft'.freeze
      def rate = BigDecimal('0.025')
      def gold_nisab_grams = BigDecimal('85')
      def debt_deductible? = false
      def hawl_calendar = :hijri
      def reset_hawl_below_nisab? = true
      def classify(kind, permissible_personal_use: nil)
        case kind.to_s
        when 'cash', 'bank_account', 'savings_account', 'investment_gold' then :zakatable
        when 'personal_house', 'personal_car' then :exempt
        when 'personal_jewelry' then permissible_personal_use == true ? :exempt : :needs_review
        when 'credit_card_debt', 'personal_loan_payable' then :not_deductible
        else :needs_review
        end
      end
    end
  end
end
