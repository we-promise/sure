class StyledFormBuilder < ActionView::Helpers::FormBuilder
  # Rails 8 renamed two field_helpers entries: :text_area -> :textarea and
  # :check_box -> :checkbox. Exclude both spellings of the non-text helpers, and
  # alias the legacy method names below so existing `form.text_area` call sites
  # stay styled. (Harmless on Rails 7.2, where the old names are present instead.)
  NON_TEXT_FIELD_HELPERS = [ :label, :check_box, :checkbox, :radio_button, :fields_for, :fields, :hidden_field, :file_field ].freeze
  class_attribute :text_field_helpers, default: field_helpers - NON_TEXT_FIELD_HELPERS

  # Options the builder handles itself instead of passing them to the input as
  # HTML attributes. `required` is left out because it's both: the builder adds
  # the label's asterisk and the input keeps the attribute.
  BUILDER_OPTIONS = [ :label, :label_tooltip, :inline, :container_class, :help_text ].freeze

  text_field_helpers.each do |selector|
    class_eval <<-RUBY_EVAL, __FILE__, __LINE__ + 1
      def #{selector}(method, options = {})
        form_options = options.slice(*BUILDER_OPTIONS, :required)
        html_options = options.except(*BUILDER_OPTIONS)

        build_field(method, form_options, html_options) do |merged_options|
          super(method, merged_options)
        end
      end
    RUBY_EVAL
  end

  # Keep `form.text_area` styled after Rails 8 renamed the helper to `textarea`.
  alias_method :text_area, :textarea if method_defined?(:textarea)

  # Number.MAX_SAFE_INTEGER: the largest whole number a browser holds exactly.
  # Kept below the class_eval above, whose line number Brakeman's ignore
  # entry records.
  DECIMAL_FIELD_LIMIT = 9_007_199_254_740_991

  def radio_button(method, tag_value, options = {})
    merged_options = { class: "form-field__radio" }.merge(options)
    super(method, tag_value, merged_options)
  end

  # The browser's own file button otherwise, unstyled beside every other
  # control. Given a label, it sits in the same bordered field as the rest;
  # the selector button is a compact chip, so the field keeps their height.
  # Without a label it comes back bare, as the dropzones use it: they pass
  # `hidden` and draw their own target, and the classes merge so that stays.
  #
  # The chip inherits its colour rather than taking `file:text-primary`: that
  # utility's dark variant is a `:where()` selector, which cannot follow the
  # pseudo-element, so the chip kept its light-mode text on a dark ground.
  FILE_FIELD_CLASSES = "w-full text-sm text-primary cursor-pointer " \
    "file:mr-2 file:px-2 file:rounded-md file:border-0 file:bg-container-inset " \
    "file:font-medium file:cursor-pointer hover:file:bg-container-inset-hover".freeze

  def file_field(method, options = {})
    form_options = options.slice(:label, :label_tooltip, :container_class, :required)
    html_options = options.except(:label, :label_tooltip, :container_class)
    html_options[:class] = @template.class_names(FILE_FIELD_CLASSES, html_options[:class])

    return super(method, html_options) unless form_options[:label]

    build_field(method, form_options, html_options) { |merged_options| super(method, merged_options) }
  end

  def select(method, choices, options = {}, html_options = {})
    field_options = normalize_options(options, html_options)

    build_field(method, field_options, html_options) do |merged_html_options|
      super(method, choices, options, merged_html_options)
    end
  end

  def collection_select(method, collection, value_method, text_method, options = {}, html_options = {})
    selected_value =
      if options.key?(:selected)
        options[:selected]
      elsif @object.respond_to?(method)
        @object.public_send(method)
      end
    placeholder = options[:prompt] || options[:include_blank] || options[:placeholder] || I18n.t("helpers.select.default_label")

    @template.render(
      DS::Select.new(
        form: self,
        method: method,
        items: collection.map { |item| { value: item.public_send(value_method), label: item.public_send(text_method), object: item } },
        selected: selected_value,
        placeholder: placeholder,
        searchable: options.fetch(:searchable, false),
        menu_placement: options[:menu_placement],
        variant: options.fetch(:variant, :simple),
        include_blank: options[:include_blank],
        label: options[:label],
        container_class: options[:container_class],
        label_tooltip: options[:label_tooltip],
        scoped_ids: options.fetch(:scoped_ids, false),
        html_options: html_options
      )
    )
  end

  def money_field(amount_method, options = {})
    @template.render partial: "shared/money_field", locals: {
      form: self,
      amount_method:,
      currency_method: options[:currency_method] || :currency,
      **options
    }
  end

  # A decimal that is not an amount of money (a share quantity, an interest
  # rate): the money field without a symbol or currency, so "3,5" or an
  # expression is read as in every amount field, where a number input drops a
  # comma decimal. `step` sets the decimals it rounds to, and the value is
  # shown with them, so leaving the field unedited changes nothing; without
  # a step ("any") it is shown as saved and kept unrounded. It is written
  # with the language's decimal separator ("6,000" in German).
  def decimal_field(method, options = {})
    options = { step: "any" }.merge(options)
    value = options.key?(:value) ? options.delete(:value) : object.try(method)
    if (range = options.delete(:in))
      options[:min] ||= range.min
      options[:max] ||= range.max
    end
    if options.delete(:auto_submit)
      # A text input auto-submits on blur; a decimal field saves only when edited.
      options[:auto_submit] = true
      options[:amount_data] = { autosubmit_trigger_event: "change" }.merge(options[:amount_data] || {})
    end

    # A saved value with more decimals than the step keeps them, shown and
    # submitted, so an unedited save does not round it.
    decimals = decimal_field_decimals(value, options[:step])
    options[:min_precision] ||= decimals if decimals && decimals > step_decimals(options[:step]).to_i

    # Not an amount of money, so not the money cap: a share quantity can
    # exceed 99999999999999 (trades.qty is decimal(34,18)). Up to the largest
    # integer the browser holds exactly, as the parser allows (amountLimit).
    options[:min] ||= -DECIMAL_FIELD_LIMIT
    options[:max] ||= DECIMAL_FIELD_LIMIT

    separator, delimiter = decimal_field_separators
    money_field(method, {
      # Written with a dot, which a submit without JavaScript reads right;
      # the field shows it with the language's separator once it connects.
      raw_value: decimal_field_text(value, decimals),
      separator: separator,
      delimiter: delimiter,
      placeholder: "",
      hide_currency: true,
      hide_symbol: true,
      # Not an amount copied from a statement: a pasted plain decimal is read
      # as typed ("0.125" in German is 0.125, not 125); a grouped paste such
      # as "1.234,56" is still read by the paste parser. Callers may override.
      paste_hint: false
    }.merge(options))
  end

  # The text a money field starts with. A step: "any" field with no fixed
  # precision (a trade's amount, price and fee) shows every stored decimal,
  # padded to the currency's precision: money_field_controller leaves that
  # text unrounded, so an auto-submitting form saves exactly what is shown.
  # blank_zero leaves a zero empty, so typing a value needs no clearing first.
  # Otherwise the amount is rounded as a decimal to the field's precision
  # (min_precision a floor over the currency's), not through a Float, which
  # keeps only about 16 significant digits and turns 0.125 into 0.12.
  def money_field_text(value, currency, precision: nil, min_precision: nil, step: nil, blank_zero: false)
    return if value.blank?

    amount = value.respond_to?(:amount) ? value.amount : value
    return if blank_zero && amount.to_d.zero?

    places = @template.money_field_display_precision(currency, precision: precision, min_precision: min_precision)
    return @template.money_field_text(amount, precision: places) unless precision.blank? && step.to_s == "any"

    whole, fraction = amount.to_d.round(10).to_s("F").split(".")
    fraction = fraction.to_s.sub(/0+\z/, "").ljust(places, "0")
    fraction.empty? ? whole : "#{whole}.#{fraction}"
  end

  def toggle(method, options = {}, checked_value = "1", unchecked_value = "0")
    field_id = field_id(method)
    field_name = field_name(method)
    checked = object ? object.send(method) : options[:checked]

    @template.render(
      DS::Toggle.new(
        id: field_id,
        name: field_name,
        checked: checked,
        disabled: options[:disabled],
        checked_value: checked_value,
        unchecked_value: unchecked_value,
        **options
      )
    )
  end

  def submit(value = nil, options = {})
    value, options = nil, value if value.is_a?(Hash)
    value ||= submit_default_value

    @template.render(
      DS::Button.new(
        text: value,
        type: "submit",
        data: (options[:data] || {}).merge({ turbo_submits_with: "Submitting..." }),
        full_width: true
      )
    )
  end

  private
    def build_field(method, options = {}, html_options = {}, &block)
      if options[:help_text].present?
        help_text_id = field_id(method, :help_text)
        describedby = [ html_options.dig(:aria, :describedby), help_text_id ].compact.join(" ")
        html_options = html_options.deep_merge(aria: { describedby: describedby })
        help_text_element = @template.tag.p(options[:help_text], id: help_text_id, class: "text-xs text-secondary px-1")
      end

      # Bare fields keep their layout, so the hint follows the input unwrapped.
      if options[:inline] || options[:label] == false
        field_element = yield({ class: "form-field__input" }.merge(html_options))
        return help_text_element ? field_element + help_text_element : field_element
      end

      label_element = build_label(method, options)
      field_element = yield({ class: "form-field__input" }.merge(html_options))

      container_classes = [ "form-field", options[:container_class] ].compact

      container = @template.tag.div class: container_classes do
        if options[:label_tooltip]
          @template.tag.div(class: "form-field__header") do
            label_element +
            @template.tag.div(class: "form-field__actions") do
              build_tooltip(options[:label_tooltip])
            end
          end +
          @template.tag.div(class: "form-field__body") do
            field_element
          end
        else
          @template.tag.div(class: "form-field__body") do
            label_element + field_element
          end
        end
      end

      return container unless help_text_element

      @template.tag.div(class: "space-y-1") { container + help_text_element }
    end

    def normalize_options(options, html_options)
      options.merge(required: options[:required] || html_options[:required])
    end

    def build_label(method, options)
      return "".html_safe unless options[:label]

      label_text = options[:label]

      if options[:required]
        label_text = @template.safe_join([
          label_text == true ? method.to_s.humanize : label_text,
          @template.tag.span("*", class: "text-destructive ml-0.5")
        ])
      end

      return label(method, class: "form-field__label") if label_text == true
      label(method, label_text, class: "form-field__label")
    end

    def build_tooltip(tooltip_text)
      return nil unless tooltip_text

      @template.tag.div(data: { controller: "tooltip" }) do
        @template.safe_join([
          @template.icon("help-circle", size: "sm", color: "default", class: "cursor-help"),
          @template.tag.div(tooltip_text, role: "tooltip", data: { tooltip_target: "tooltip" }, class: "tooltip bg-gray-700 text-sm p-2 rounded w-64 text-white")
        ])
      end
    end

    # The decimals a decimal field shows: the step's, or the saved value's
    # own when it has more; nil for a step of "any" or a value that is not a
    # finite number, which is shown as saved.
    # A numeric string (a loan's rate-change rows) counts as its number.
    def decimal_field_decimals(value, step)
      decimals = step_decimals(step)
      number = value.is_a?(String) ? BigDecimal(value, exception: false) : value
      return if decimals.nil? || !number.is_a?(Numeric) || !number.to_f.finite?

      [ decimals, value_decimals(number) ].max
    end

    # Every decimal of a saved value, up to 18 (the largest scale in the
    # schema, trades.qty). amount_decimals stops at 10, which is enough for
    # money but would cut a quantity or rate with more.
    def value_decimals(number)
      _sign, digits, _base, exponent = BigDecimal(number.to_s).split
      (digits.sub(/0+\z/, "").length - exponent).clamp(0, 18)
    rescue ArgumentError, TypeError
      0
    end

    # The language's decimal separator and grouping, when the amount parser
    # can read them. It reads only "." and "," (evaluate_amount_expression.js),
    # so a language with another separator (fa writes "٫") gets the dot, or
    # every saved value would be shown as invalid.
    def decimal_field_separators
      separator = I18n.t("number.format.separator", default: ".")
      return [ ".", "," ] unless [ ".", "," ].include?(separator)

      delimiter = I18n.t("number.format.delimiter", default: ",")
      [ separator, delimiter == separator ? "" : delimiter ]
    end

    # A decimal field's text, as normalizing it on blur would write it; text
    # (a rate as entered) is shown as given.
    def decimal_field_text(value, decimals)
      return @template.plain_decimal_text(value) if decimals.nil? || value.is_a?(String)

      @template.money_field_text(value, precision: decimals)
    end

    # 0.005 has 3 decimals and 100 has none; nil for "any" or a non-number.
    def step_decimals(step)
      decimal = BigDecimal(step.to_s, exception: false)
      return unless decimal&.positive?

      decimal.to_s("F").split(".").last.sub(/0+\z/, "").length
    end
end
