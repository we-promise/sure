# frozen_string_literal: true

module OpenfeedAccount::DataHelpers
  extend ActiveSupport::Concern

  private

    def parse_decimal(value)
      decimal = BigDecimal(value.to_s, exception: false)
      decimal if decimal&.finite?
    end
end
