class Zakat::NisabPanelComponent < ApplicationComponent
  attr_reader :nisab

  def initialize(nisab:)
    @nisab = nisab
  end

  def standard_label
    metal = I18n.t("zakat.metal_prices.index.metals.#{nisab.standard}", default: nisab.standard.to_s.humanize)
    I18n.t("zakat.show.nisab.standard_with_grams", standard: metal, grams: nisab.grams)
  end

  def source_label
    return I18n.t("zakat.show.nisab.unknown") if nisab.price_source.blank?

    I18n.t("zakat.metal_prices.index.sources.#{nisab.price_source}", default: nisab.price_source.to_s.humanize)
  end

  def price_date_label
    return I18n.t("zakat.show.nisab.unknown") if nisab.price_date.blank?

    helpers.format_date(nisab.price_date, :long)
  end
end
