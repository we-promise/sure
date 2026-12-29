# frozen_string_literal: true

require "test_helper"

# The calculator (operator row, live result) is for figures someone works
# out: amounts, quantities, exchange rates. A setting, a rate or a rule or
# filter limit is typed once, so it passes calculator: false. See "Choosing a
# number field" in docs/llm-guides/design-system.md.
class CalculatorChoiceTest < ActiveSupport::TestCase
  SETTINGS_VIEWS = "app/views/settings/"

  # calculator: false outside settings, with why.
  CALCULATOR_FREE_FIELDS = {
    "app/views/credit_cards/_form.html.erb" => {
      "apr" => "a rate",
      "after_intro_apr" => "a rate",
      "minimum_payment_percent" => "a percentage"
    },
    "app/views/goals/_form.html.erb" => { "expected_annual_return_percent" => "a rate" },
    "app/views/loans/_form.html.erb" => {
      "interest_rate" => "a rate",
      "insurance_rate" => "a rate"
    },
    "app/views/loans/_rate_change_row.html.erb" => { "rate" => "a rate" },
    "app/views/portfolios/edit_allocation_targets.html.erb" => {
      "asset_class" => "a target percentage",
      "band" => "a rebalancing threshold"
    },
    "app/views/portfolios/edit_x_ray_settings.html.erb" => { "name" => "a portfolio risk threshold" },
    "app/views/retirement_plans/_form.html.erb" => {
      "safe_withdrawal_rate_percent" => "a rate",
      "expected_annual_return_percent" => "a rate",
      "savings_rate_percent" => "a percentage",
      "inflation_rate_percent" => "a rate",
      "return_volatility_percent" => "a percentage"
    },
    "app/views/rule/actions/_split_row.html.erb" => { "share" => "a rule split share" },
    "app/views/rule/conditions/_amount_value.html.erb" => { "value" => "a rule condition limit" },
    "app/views/transactions/searches/filters/_amount_filter.html.erb" => { "amount" => "a filter limit" }
  }.freeze

  # A name like a rate or a share means calculator: false, except these,
  # which keep the calculator, with why.
  RATE_LIKE_NAME = /rate|apr|percent|threshold|probability|share/i
  CALCULATOR_KEPT_NAMES = {
    "exchange_rate" => "worked out from two amounts (1 / 0.92)",
    "per_share_cost_basis" => "an amount per share, worked out from a total"
  }.freeze

  GUIDE = "the \"Choosing a number field\" table in docs/llm-guides/design-system.md"

  # A call's whole argument list is read, so arguments over several lines are
  # seen: up to the end of its ERB tag, or in a component's Ruby up to the
  # closing parenthesis.
  FIELD_CALL = /\.(?:money_field|decimal_field)[\s(]+:?["']?([\w\[\]\#{}]+)["']?/
  CALCULATOR_OFF = /\bcalculator:\s*false\b/

  test "every number field in settings has no calculator" do
    with_calculator = field_calls.select { |path, _field, off| path.start_with?(SETTINGS_VIEWS) && !off }

    assert_empty with_calculator.map { |path, field, _| "#{path}: #{field}" }, <<~MESSAGE
      A setting is typed once, not worked out: pass calculator: false.
      See #{GUIDE}.
    MESSAGE
  end

  test "calculator: false outside settings is listed with its reason" do
    unlisted = field_calls.select do |path, field, off|
      off && !path.start_with?(SETTINGS_VIEWS) && !CALCULATOR_FREE_FIELDS.dig(path, field)
    end

    assert_empty unlisted.map { |path, field, _| "#{path}: #{field}" }, <<~MESSAGE
      Only a rate, a percentage or a rule or filter limit drops the calculator.
      If this field is one, list it in CALCULATOR_FREE_FIELDS in #{__FILE__}
      with the reason; otherwise keep the calculator. See #{GUIDE}.
    MESSAGE
  end

  test "a field named like a rate or a share has no calculator" do
    with_calculator = field_calls.select do |_path, field, off|
      !off && field.match?(RATE_LIKE_NAME) && !CALCULATOR_KEPT_NAMES.key?(field)
    end

    assert_empty with_calculator.map { |path, field, _| "#{path}: #{field}" }, <<~MESSAGE
      A rate, percentage, threshold or share is typed once: pass
      calculator: false. If it is really worked out from other figures, list
      the name in CALCULATOR_KEPT_NAMES in #{__FILE__} with the reason.
      See #{GUIDE}.
    MESSAGE
  end

  test "every name that keeps the calculator is still used with it" do
    used = field_calls.reject { |_path, _field, off| off }.map { |_path, field, _| field }.to_set

    assert_empty CALCULATOR_KEPT_NAMES.keys.reject { |name| used.include?(name) }, "remove these from CALCULATOR_KEPT_NAMES"
  end

  test "every listed calculator-free field still exists" do
    found = field_calls.select { |_path, _field, off| off }.map { |path, field, _| [ path, field ] }.to_set
    stale = CALCULATOR_FREE_FIELDS.flat_map { |path, fields| fields.keys.map { |field| [ path, field ] } }
                                  .reject { |entry| found.include?(entry) }

    assert_empty stale.map { |path, field| "#{path}: #{field}" }, "remove these from CALCULATOR_FREE_FIELDS"
  end

  test "the scan reads the field and calculator: false over several lines" do
    assert_equal [ [ "apr", true ] ], calls_in("<%= f.decimal_field :apr,\n  calculator: false,\n  step: 0.01 %>")
    assert_equal [ [ "amount", false ] ], calls_in("<%= f.money_field(:amount, label: \"x\") %>")
    assert_equal [ [ 'bayes_settings[#{key}]', false ] ], calls_in('<%= f.decimal_field "bayes_settings[#{key}]" %>')
    assert_equal [ [ "rate", true ], [ "fee", false ] ],
                 calls_in("form.decimal_field(:rate, calculator: false, step: rate_step(1))\nform.money_field(:fee)", ruby: true)
  end

  private
    def field_calls
      @field_calls ||= Dir[Rails.root.join("app/{views,components}/**/*.{erb,rb}")].flat_map do |file|
        path = Pathname(file).relative_path_from(Rails.root).to_s
        calls_in(File.read(file), ruby: file.end_with?(".rb")).map { |field, off| [ path, field, off ] }
      end
    end

    def calls_in(code, ruby: false)
      code = ruby ? code.gsub(/^\s*#.*$/, "") : code.gsub(/<%#.*?%>/m, "")
      calls = []
      code.scan(FIELD_CALL) do
        match = Regexp.last_match
        args = ruby ? balanced_arguments(code, match.begin(0)) : code[match.end(0)...(code.index("%>", match.end(0)) || code.length)]
        calls << [ match[1], args.match?(CALCULATOR_OFF) ]
      end
      calls
    end

    # From the call's opening parenthesis to the one that closes it.
    def balanced_arguments(code, from)
      open = code.index("(", from) or return ""
      depth = 0
      code[open..].each_char.with_index(open) do |char, index|
        depth += 1 if char == "("
        depth -= 1 if char == ")"
        return code[open..index] if depth.zero?
      end
      code[open..]
    end
end
