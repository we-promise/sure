module FitrHelper
  def fitr_nav_items
    [
      [ "overview", fitr_root_path ],
      [ "history", fitr_seasons_path ],
      [ "people", fitr_people_path ],
      [ "settings", fitr_rates_path ]
    ]
  end

  # The sub-nav item a page belongs to. A season's own pages, its people,
  # method and payments, sit under History.
  def fitr_nav_section
    case controller_name
    when "seasons" then action_name == "current" ? "overview" : "history"
    when "selections", "method_changes", "payments" then "history"
    when "people" then "people"
    when "rates", "settings" then "settings"
    end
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
    return format_money(Money.new(fitr_minor_unit_round(value, currency), currency)) if currency

    t("fitr.quantity", quantity: fitr_quantity_number(value), unit: unit)
  end

  # Quantities are stored to three places and shown without trailing zeros:
  # 12.5, 12,500.
  def fitr_quantity_number(value)
    number_with_precision(value, precision: 3, strip_insignificant_zeros: true, delimiter: t("number.format.delimiter"))
  end

  # Cash is stored to four places and shown rounded half up to the
  # currency's minor unit: two places for ILS, none for JPY, three for KWD.
  def fitr_minor_unit_round(value, currency)
    value.to_d.round(fitr_minor_unit_places(currency), BigDecimal::ROUND_HALF_UP)
  end

  def fitr_minor_unit_places(currency) = Money::Currency.new(currency).default_precision

  # Whether showing a cash value rounds it, so the page can say so.
  def fitr_rounded_for_display?(value, currency)
    !value.nil? && !currency.nil? && fitr_minor_unit_round(value, currency) != value
  end

  # A form field with its own errors under it. The block renders the field;
  # pass it fitr_field_aria so the input points at those errors.
  def fitr_field(record, attribute, &block)
    tag.div(class: "space-y-1") { safe_join([ capture(&block), fitr_field_error(record, attribute) ]) }
  end

  # A field's own errors, shown under it on a form.
  def fitr_field_error(record, attribute)
    messages = record.errors.full_messages_for(attribute)
    return if messages.empty?

    tag.p(messages.to_sentence, id: fitr_field_error_id(record, attribute), class: "text-xs text-destructive px-1",
                                data: { fitr_error: attribute })
  end

  # Attributes that mark a field invalid and point it at its errors.
  def fitr_field_aria(record, attribute)
    return {} if record.errors[attribute].empty?

    { invalid: true, describedby: fitr_field_error_id(record, attribute) }
  end

  # Errors that have no field of their own on the form, for the alert above it.
  def fitr_form_errors(record, fields)
    record.errors.reject { |error| fields.include?(error.attribute) }.map(&:full_message)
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

  # A figure in the season's own unit or currency.
  def fitr_season_amount(season, value)
    season.food? ? fitr_amount(value, unit: season.unit) : fitr_amount(value, currency: season.currency)
  end

  def fitr_required(season, value) = fitr_season_amount(season, value)

  # A payment in its own unit or currency.
  def fitr_payment_amount(payment)
    payment.food? ? fitr_amount(payment.quantity, unit: payment.unit) : fitr_amount(payment.amount, currency: payment.currency)
  end

  FITR_STATUS_TONES = { draft: :neutral, pending: :warning, partially_paid: :info, completed: :success }.freeze

  def fitr_status_tone(status) = FITR_STATUS_TONES.fetch(status)

  # The option ticked on a season's rate form: the one being reviewed, else
  # the season's own source and method.
  def fitr_selected_rate_option(season, change)
    return fitr_rate_option_value(change.giving_method, fitr_source_key(change.source)) if change

    source = (season.reference_key && "reference:#{season.reference_key}") || (season.fitr_rate_id && "rate:#{season.fitr_rate_id}")
    fitr_rate_option_value(season.giving_method, source) if source && season.giving_method
  end

  # One option per source and method the source can be applied with; cash
  # only where the source has an amount and, if verified, permits it.
  def fitr_rate_options(references, rates)
    (references.to_a + rates.to_a).flat_map do |source|
      Fitr::RateChange.methods_for(source).map do |method|
        {
          value: fitr_rate_option_value(method, fitr_source_key(source)),
          method: method,
          label: t("fitr.seasons.rate_form.#{method}_option", amount: method == "food" ? fitr_food(source) : fitr_cash(source)),
          hint: fitr_rate_option_hint(source)
        }
      end
    end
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
    def fitr_field_error_id(record, attribute) = "#{record.model_name.param_key}_#{attribute}_error"

    def fitr_rate_option_value(method, source_key) = "#{method}|#{source_key}"

    def fitr_source_key(source)
      source.is_a?(FitrRate) ? "rate:#{source.id}" : "reference:#{source.key}"
    end

    def fitr_rate_option_hint(source)
      host = source.source_url.present? ? fitr_source_label(source.source_url) : t("fitr.none")
      return t("fitr.seasons.rate_form.rate_hint", source: host) if source.is_a?(FitrRate)

      key = source.cash? && !source.cash_permitted ? "reference_hint_no_cash" : "reference_hint"
      t("fitr.seasons.rate_form.#{key}", source: host)
    end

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
