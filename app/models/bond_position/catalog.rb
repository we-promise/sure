# Presets for common government bills and notes. Choosing one fixes the bond's
# type, term and coupon schedule, so the user enters only the purchase date,
# the amount paid and the rate.
class BondPosition::Catalog
  Product = Data.define(:code, :subtype, :term_months, :coupon_frequency, :term_days) do
    def initialize(term_days: nil, **attributes)
      super
    end

    # Bills sold by the week mature after an exact number of days, which a
    # month count can't express; term_months is the rounded value shown.
    def maturity_date_for(purchased_on)
      term_days ? purchased_on + term_days.days : purchased_on + term_months.months
    end

    def label
      I18n.t("bond_positions.products.#{code}")
    end
  end

  PRODUCTS = [
    Product.new(code: "us_t_bill_4w", subtype: "zero_coupon", term_months: 1, term_days: 28, coupon_frequency: "at_maturity"),
    Product.new(code: "us_t_bill_52w", subtype: "zero_coupon", term_months: 12, term_days: 364, coupon_frequency: "at_maturity"),
    Product.new(code: "us_t_note_2y", subtype: "fixed_coupon", term_months: 24, coupon_frequency: "semi_annual"),
    Product.new(code: "us_t_note_10y", subtype: "fixed_coupon", term_months: 120, coupon_frequency: "semi_annual"),
    Product.new(code: "es_letra_3m", subtype: "zero_coupon", term_months: 3, coupon_frequency: "at_maturity"),
    Product.new(code: "es_letra_6m", subtype: "zero_coupon", term_months: 6, coupon_frequency: "at_maturity"),
    Product.new(code: "es_letra_12m", subtype: "zero_coupon", term_months: 12, coupon_frequency: "at_maturity")
  ].index_by(&:code).freeze

  class << self
    def find(code)
      PRODUCTS[code.to_s]
    end

    def codes
      PRODUCTS.keys
    end

    def options_for_select
      PRODUCTS.values.map { |product| [ product.label, product.code ] }
    end

    # What the form fills in and locks when a product is picked.
    def form_defaults
      PRODUCTS.transform_values { |product| product.to_h.slice(:subtype, :term_months, :coupon_frequency) }
    end
  end
end
