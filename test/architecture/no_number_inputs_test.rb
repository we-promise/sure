# frozen_string_literal: true

require "test_helper"

# A number input drops a comma decimal in Chromium ("12,50" is lost, or read
# as 1250), so an amount uses money_field and any other decimal (a quantity,
# a rate) uses decimal_field. Only a whole number, where a comma cannot mean
# a decimal point, may stay a number input, and is listed here with why.
class NoNumberInputsTest < ActiveSupport::TestCase
  WHOLE_NUMBER_FIELDS = {
    "app/views/credit_cards/_form.html.erb" => { "due_days_after_close" => "a number of days" },
    "app/views/goals/_form.html.erb" => { "target_months" => "months to reach a goal" },
    "app/views/import/configurations/_transaction_import.html.erb" => { "rows_to_skip" => "a row count" },
    "app/views/loans/_form.html.erb" => { "term_months" => "a loan term in months" },
    "app/views/properties/_form.html.erb" => {
      "year_built" => "a year",
      "area_value" => "an integer column (properties.area_value)"
    },
    "app/views/properties/_overview_fields.html.erb" => {
      "year_built" => "a year",
      "area_value" => "an integer column (properties.area_value)"
    },
    "app/views/recurring_transactions/_form.html.erb" => {
      "frequency_interval" => "every N days, weeks or months",
      "end_after_count" => "an occurrence count"
    },
    "app/views/retirement_plans/_form.html.erb" => {
      "birth_year" => "a year",
      "end_age" => "an age in years",
      "success_target_percent" => "a whole percentage (step 1)"
    },
    "app/views/retirement_plans/streams/_form.html.erb" => {
      "start_year" => "a year",
      "end_year" => "a year"
    },
    "app/views/settings/classifiers/_number_input.html.erb" => {
      'bayes_settings[#{key}]' => "an Integer-default classifier setting (a count, or a grace period in days)"
    },
    "app/views/settings/hostings/_llm_provider_selector.html.erb" => { "llm_max_items_per_call" => "an item count" },
    "app/views/settings/hostings/_openai_settings.html.erb" => {
      "llm_context_window" => "a token count",
      "llm_max_response_tokens" => "a token count",
      "openai_request_timeout" => "whole seconds",
      "ai_response_timeout" => "whole seconds",
      "ai_health_probe_timeout" => "whole seconds"
    },
    "app/views/settings/hostings/_page_cache_setting.html.erb" => { "name" => "whole seconds or entries per cache setting" },
    "app/views/sharesight_accounts/_settings_fields.html.erb" => { "settlement_window_days" => "a day count" },
    "app/views/vehicles/_form.html.erb" => {
      "year" => "a year",
      "mileage_value" => "an integer column (vehicles.mileage_value)"
    }
  }.freeze

  # Whole statements are scanned, so a call whose arguments start on the next
  # line or a type given with a hash rocket is found too.
  NUMBER_FIELD_CALL = /\bnumber_field(?:_tag)?[\s(]+["':]?([\w\[\]\#{}]+)/
  NUMBER_TYPE = /(?<![\w-])["']?type["']?\s*(?::|=>|=)\s*["':]?number\b/
  DECIMAL_INPUTMODE = /(?<![\w-])["':]?inputmode["']?\s*(?::|=>|=)\s*["':]?decimal\b/
  MONEY_FIELD = "app/views/shared/_money_field.html.erb"
  DECIMAL_FIELD_CALL = /\.(?:money_field|decimal_field)[\s(]+:?["']?([\w\[\]\#{}]+)/

  test "only whole numbers use a number input" do
    unexpected = number_inputs.reject do |path, field|
      WHOLE_NUMBER_FIELDS.dig(path, field)
    end

    assert_empty unexpected.map { |path, field| "#{path}: #{field}" }, <<~MESSAGE
      A number input drops a comma decimal in Chromium. Use form.money_field
      for an amount or form.decimal_field for any other decimal (a quantity,
      a rate, a share). A whole number may stay a number_field: list it in
      WHOLE_NUMBER_FIELDS in #{__FILE__} with the reason.
    MESSAGE
  end

  test "every listed whole-number field still exists" do
    found = number_inputs.to_set
    stale = WHOLE_NUMBER_FIELDS.flat_map { |path, fields| fields.keys.map { |field| [ path, field ] } }
                               .reject { |entry| found.include?(entry) }

    assert_empty stale.map { |path, field| "#{path}: #{field}" }, "remove these from WHOLE_NUMBER_FIELDS"
  end

  test "the scan finds a decimal inputmode written on one line or over several" do
    assert decimal_inputmode?('<%= text_field_tag :rate, nil, inputmode: "decimal" %>')
    assert decimal_inputmode?(%(<%= text_field_tag :rate, nil,\n      inputmode:\n        "decimal" %>))
    assert decimal_inputmode?('<input inputmode="decimal">')
    assert decimal_inputmode?(%(<%= text_field_tag :rate, nil, "inputmode" => "decimal" %>))
    assert decimal_inputmode?(%(<%= text_field_tag :rate, nil, 'inputmode' => 'decimal' %>))
    assert decimal_inputmode?(%(<%= text_field_tag :rate, nil, :inputmode => "decimal" %>))
    assert_not decimal_inputmode?('<input inputmode="numeric">')
  end

  test "the scan finds number inputs written over several lines or with a hash rocket" do
    assert_equal [ "apr" ], number_inputs_in("<%= form.number_field(\n  :apr, step: 0.01) %>")
    assert_equal [ 'bayes_settings[#{key}]' ], number_inputs_in('<%= number_field_tag "bayes_settings[#{key}]", 1 %>')
    assert_equal [ "type number" ], number_inputs_in('<%= tag.input("type" => "number") %>')
    assert_equal [ "type number" ], number_inputs_in('<input type="number">')
    assert_empty number_inputs_in('<p data-requirement-type="number"></p>')
  end

  # The other way round: a whole-number column takes a number_field (no comma
  # to lose, and the browser's number keyboard); a money or decimal field
  # would take "2,5" and the column would drop the fraction. A name that is a
  # decimal column in another model is left alone, as the view does not say
  # which model it is.
  test "a whole-number column is not a money or decimal field" do
    integer_only = column_names(:integer) - column_names(:decimal, :float)
    wrong = view_files.flat_map do |path, lines|
      lines.reject { |line| comment?(line) }.join.scan(DECIMAL_FIELD_CALL).flatten
           .select { |field| integer_only.include?(field) }.map { |field| "#{path}: #{field}" }
    end

    assert_empty wrong, <<~MESSAGE
      This column holds whole numbers: use form.number_field and list it in
      WHOLE_NUMBER_FIELDS in #{__FILE__} with the reason.
    MESSAGE
  end

  test "the column scan sees whole-number and decimal columns" do
    assert_includes column_names(:integer) - column_names(:decimal, :float), "term_months"
    assert_includes column_names(:decimal), "interest_rate"
  end

  # A hand-built decimal text input skips the money field's reading of a
  # comma, an expression and the currency's precision, and what it submits.
  test "only the money field builds a decimal text input" do
    # Whole statements are scanned, so a value on the next line is found too.
    hand_built = view_files.filter_map do |path, lines|
      next if path == MONEY_FIELD

      path if decimal_inputmode?(lines.reject { |line| comment?(line) }.join)
    end

    assert_empty hand_built.uniq, "use form.money_field or form.decimal_field instead of inputmode: \"decimal\""
  end

  # The keypad or the full keyboard follows from the calculator and min in
  # one helper (money_field_inputmode), so no field picks its own.
  test "the money field takes its keyboard from money_field_inputmode" do
    source = File.read(Rails.root.join(MONEY_FIELD))

    assert_includes source, "inputmode: money_field_inputmode(calculator: calculator, min: amount_min)"
    assert_not decimal_inputmode?(source.lines.reject { |line| comment?(line) }.join),
      "#{MONEY_FIELD} sets inputmode only through money_field_inputmode"
  end

  private
    def view_files
      Dir[Rails.root.join("app/{views,components}/**/*.{erb,rb}")].map do |file|
        [ Pathname(file).relative_path_from(Rails.root).to_s, File.read(file).lines ]
      end
    end

    def comment?(line)
      line.lstrip.start_with?("#", "<%#")
    end

    def number_inputs
      view_files.flat_map do |path, lines|
        number_inputs_in(lines.reject { |line| comment?(line) }.join).map { |field| [ path, field ] }
      end
    end

    def column_names(*types)
      Rails.application.eager_load!
      ApplicationRecord.descendants.reject(&:abstract_class?).select(&:table_exists?)
                       .flat_map { |model| model.columns.select { |column| types.include?(column.type) }.map(&:name) }
                       .to_set
    end

    def decimal_inputmode?(code)
      code.match?(DECIMAL_INPUTMODE)
    end

    def number_inputs_in(code)
      code.scan(NUMBER_FIELD_CALL).map(&:first) + code.scan(NUMBER_TYPE).map { "type number" }
    end
end
