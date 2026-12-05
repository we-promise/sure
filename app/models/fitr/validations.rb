# Validations shared by the Fitr models, mirroring the check constraints on
# their tables so a bad value is a form error rather than a database error.
module Fitr::Validations
  extend ActiveSupport::Concern

  REGION_FORMAT = /\A[A-Z]{2}\z/
  CURRENCY_FORMAT = /\A[A-Z]{3}\z/

  def self.known_region?(code)
    code.is_a?(String) && code.match?(REGION_FORMAT) && ISO3166::Country.new(code).present?
  end

  def self.known_currency?(code)
    code.is_a?(String) && code.match?(CURRENCY_FORMAT) && Money::Currency.new(code).iso_code == code
  rescue Money::Currency::UnknownCurrencyError
    false
  end

  class_methods do
    # Greater than zero and finite; Postgres would sort NaN above every number.
    def validates_fitr_positive(*names)
      validates(*names, numericality: { greater_than: 0 }, allow_nil: true)
      validate { names.each { |name| fitr_finite(name) } }
    end

    def validates_fitr_region(name, allow_nil: false, **options)
      validate(**options) { fitr_known(name, allow_nil) { |value| Fitr::Validations.known_region?(value) } }
    end

    def validates_fitr_currency(name, allow_nil: false, **options)
      validate(**options) { fitr_known(name, allow_nil) { |value| Fitr::Validations.known_currency?(value) } }
    end
  end

  private
    def fitr_finite(name)
      value = self[name]
      errors.add(name, :not_finite) if value.respond_to?(:finite?) && !value.finite?
    end

    def fitr_known(name, allow_nil)
      value = self[name]
      if value.nil?
        errors.add(name, :blank) unless allow_nil
      elsif !yield(value)
        errors.add(name, :invalid)
      end
    end
end
