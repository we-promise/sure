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
    # Greater than zero and finite (Postgres would sort NaN above every
    # number), and within the column's precision and scale, which would
    # otherwise round the input silently or overflow in the database.
    def validates_fitr_positive(*names)
      validates(*names, numericality: { greater_than: 0 }, allow_nil: true)
      validate { names.each { |name| fitr_finite(name) && fitr_fits_column(name) } }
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
      return true unless value.respond_to?(:finite?) && !value.finite?

      errors.add(name, :not_finite)
      false
    end

    def fitr_fits_column(name)
      column = self.class.columns_hash.fetch(name.to_s)
      input = fitr_decimal_input(name)
      return if input.nil? || !input.finite?

      limit = BigDecimal(10)**(column.precision - column.scale)
      if input.abs >= limit
        errors.add(name, :less_than, count: limit.to_i)
      elsif input.round(column.scale) != input
        errors.add(name, :too_precise, count: column.scale)
      end
    end

    # The value as entered, before the column's scale rounds it.
    def fitr_decimal_input(name)
      raw = read_attribute_before_type_cast(name)
      return if raw.nil?

      raw.is_a?(BigDecimal) ? raw : BigDecimal(raw.to_s.strip)
    rescue ArgumentError, TypeError
      nil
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
