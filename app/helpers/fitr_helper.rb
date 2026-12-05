module FitrHelper
  def fitr_nav_items
    [
      [ "overview", fitr_root_path ],
      [ "seasons", fitr_seasons_path ],
      [ "people", fitr_people_path ],
      [ "settings", fitr_rates_path ]
    ]
  end

  def fitr_hijri_year(year)
    t("fitr.hijri_year", year: year)
  end

  def fitr_region_label(code)
    return t("fitr.not_set") if code.blank?

    english = LanguagesHelper::COUNTRY_MAPPING[code.to_sym]&.split(" ", 2)&.last
    t("countries.#{code}", default: english || code)
  end

  def fitr_relationship_label(relationship)
    t("fitr.relationships.#{relationship}")
  end

  def fitr_relationship_options
    FitrPerson::RELATIONSHIPS.map { |relationship| [ fitr_relationship_label(relationship), relationship ] }
  end

  def fitr_currency_options
    Money::Currency.as_options.map { |currency| [ currency_label(currency), currency.iso_code ] }
  end

  # A quantity in kg or g, or a cash amount in its currency.
  def fitr_amount(value, unit: nil, currency: nil)
    return t("fitr.none") if value.nil?
    return format_money(Money.new(value, currency)) if currency

    t("fitr.quantity", quantity: number_with_precision(value, precision: 3, strip_insignificant_zeros: true), unit: unit)
  end

  # The host of a source link, which says more than "Source" in a list.
  def fitr_source_label(url)
    URI.parse(url).host.presence || url
  rescue URI::InvalidURIError
    url
  end

  def fitr_food(record)
    return t("fitr.none") if record.quantity_per_person.nil?

    amount = fitr_amount(record.quantity_per_person, unit: record.unit)
    record.food_type.present? ? t("fitr.food_with_type", amount: amount, food_type: record.food_type) : amount
  end

  def fitr_cash(record)
    fitr_amount(record.cash_per_person, currency: record.currency)
  end

  def fitr_per_person(season)
    season.food? ? fitr_amount(season.quantity_per_person, unit: season.unit) : fitr_amount(season.cash_per_person, currency: season.currency)
  end

  def fitr_required(season, value)
    season.food? ? fitr_amount(value, unit: season.unit) : fitr_amount(value, currency: season.currency)
  end

  # The rate source ticked on a season's rate form: the one being reviewed,
  # else the one the season has.
  def fitr_selected_source(season)
    params[:source].presence ||
      (season.reference_key && "reference:#{season.reference_key}") ||
      (season.fitr_rate_id && "rate:#{season.fitr_rate_id}")
  end

  def fitr_selected_method(season)
    params[:giving_method].presence || season.giving_method || "food"
  end

  FITR_TERMS = %i[giving_method per_person food_type origin source reference_on required].freeze

  # Rows comparing a season's rate now and after a rate change.
  def fitr_rate_change_rows(change)
    before = change.before
    after = change.after
    FITR_TERMS.map do |key|
      { label: t("fitr.terms.#{key}"), before: before && fitr_term(before, key), after: fitr_term(after, key) }
    end
  end

  private
    def fitr_term(terms, key)
      case key
      when :giving_method then t("fitr.giving_methods.#{terms.giving_method}", default: t("fitr.none"))
      when :per_person then fitr_amount(terms.per_person, unit: terms.unit, currency: terms.currency)
      when :required then fitr_amount(terms.required, unit: terms.unit, currency: terms.currency)
      when :food_type then terms.food_type.presence || t("fitr.none")
      when :origin then t("fitr.origins.#{terms.origin}")
      when :source then terms.source_url.presence || t("fitr.none")
      when :reference_on then terms.reference_on ? l(terms.reference_on, format: :long) : t("fitr.none")
      end
    end
end
