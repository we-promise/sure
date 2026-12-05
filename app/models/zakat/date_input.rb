class Zakat::DateInput < ApplicationRecord
  self.table_name = "zakat_date_inputs"
  self.filter_attributes += %i[gold_price_per_gram silver_price_per_gram gold_quote_source silver_quote_source]

  belongs_to :profile, class_name: "Zakat::Profile", foreign_key: :zakat_profile_id, inverse_of: :date_inputs

  validates :as_of, uniqueness: { scope: :zakat_profile_id }
  validates :capacity_status, inclusion: { in: Zakat::Contract::CAPACITY }
  validates :continuity_status, inclusion: { in: Zakat::Contract::CONTINUITY }

  validate do
    Zakat::Contract.validate_as_of(self)
    Zakat::Contract.validate_currency(self, :currency)
    errors.add(:profile, :invalid) if Current.user && profile&.user != Current.user
    %i[inventory_complete no_other_qualifying_debts].each do |attribute|
      raw = read_attribute_before_type_cast(attribute)
      errors.add(attribute, :invalid) unless [ nil, true, false, "true", "false", "1", "0" ].include?(raw)
    end
    validate_hawl
    %w[gold silver].each { |metal| validate_quote(metal) }
  end

  private
    def validate_hawl
      start = read_attribute_before_type_cast(:hawl_start_on)
      anniversary = read_attribute_before_type_cast(:lunar_anniversary_on)
      return if start.blank? && anniversary.blank? && continuity_status == "unknown"

      start = Zakat::Contract.date(start)
      anniversary = Zakat::Contract.date(anniversary)
      unless start && anniversary && as_of && start.between?(Date.current - 30.years, as_of) && [ 354, 355 ].include?((anniversary - start).to_i)
        errors.add(:lunar_anniversary_on, :invalid)
      end
    end

    def validate_quote(metal)
      price_attr = "#{metal}_price_per_gram"
      date_attr = "#{metal}_quote_on"
      currency_attr = "#{metal}_quote_currency"
      source_attr = "#{metal}_quote_source"
      values = [ price_attr, date_attr, currency_attr, source_attr ].map { |attribute| read_attribute_before_type_cast(attribute) }
      return if values.all?(&:blank?)

      Zakat::Contract.validate_currency(self, currency_attr)
      Zakat::Contract.validate_decimal(self, price_attr, precision: 24, scale: 12, positive: true)
      errors.add(price_attr, :blank) if values.first.blank?
      quote_date = Zakat::Contract.date(values[1])
      errors.add(date_attr, :invalid) unless quote_date && as_of && quote_date <= as_of
      errors.add(source_attr, :invalid) unless values.last.present? && values.last.size <= 255
    end
end
