module Zakat
  module Config
    def self.values
      @values ||= Rails.application.config_for(:zakat)
    end

    def self.rate = BigDecimal(values[:rate].to_s)
    def self.lunar_year_days = Integer(values[:lunar_year_days])
    def self.troy_ounce_grams = BigDecimal(values[:troy_ounce_grams].to_s)
    def self.nisab_grams(metal) = BigDecimal(values.dig(:nisab_grams, metal.to_sym).to_s)
    def self.settings_version = Integer(values[:settings_version])
  end
end
