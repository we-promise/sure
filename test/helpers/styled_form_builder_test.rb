require "test_helper"

class StyledFormBuilderTest < ActionView::TestCase
  include ApplicationHelper

  setup do
    @builder = StyledFormBuilder.new(:account_statement, nil, self, {})
  end

  test "a labelled file field sits in a form field with its label" do
    field = Nokogiri::HTML.fragment(@builder.file_field(:files, label: "Statement files")).at(".form-field")

    assert field, "expected the file input wrapped in a .form-field"
    assert_equal "account_statement_files", field.at("label.form-field__label")["for"]
    assert_includes field.at("input[type=file]")["class"].split, "file:bg-container-inset"
  end

  # text-destructive inverts in dark mode; a raw palette class does not.
  test "a required field marks its label with the destructive token" do
    field = Nokogiri::HTML.fragment(@builder.text_field(:name, label: "Name", required: true))
    marker = field.at("label.form-field__label span")

    assert marker, "expected a required marker in the label"
    assert_equal "*", marker.text
    assert_includes marker["class"].split, "text-destructive"
  end

  # The dropzones pass `hidden` and draw their own target: no wrapper, and
  # their classes merged in rather than replaced.
  test "an unlabelled file field comes back bare and keeps the caller's classes" do
    fragment = Nokogiri::HTML.fragment(@builder.file_field(:files, class: "hidden"))

    assert_nil fragment.at(".form-field")
    assert_includes fragment.at("input[type=file]")["class"].split, "hidden"
  end

  # Shown with the step's decimals, as blur would normalize it, so leaving
  # an auto-submitting field unedited does not save it.
  test "a decimal field is a money field without symbol or currency, shown with its step's decimals" do
    builder = StyledFormBuilder.new(:family, nil, self, {})
    field = Nokogiri::HTML.fragment(builder.decimal_field(:threshold, label: "Threshold", value: 0.8, in: 0..1, step: 0.05, auto_submit: true))
    container = field.at("[data-controller='money-field']")
    input = field.at("input[name='family[threshold]']")

    assert_equal "text", input["type"]
    assert_equal "decimal", input["inputmode"]
    assert_equal "0.80", input["value"]
    assert_equal "0", container["data-money-field-min-value"]
    assert_equal "1", container["data-money-field-max-value"]
    assert_equal "change", input["data-autosubmit-trigger-event"]
    assert_nil field.at("select")
    assert_includes field.at("[data-money-field-target='symbol']")["class"].split, "hidden"
    # A pasted plain decimal is read as typed, not by the statement paste parser.
    assert_equal "false", container["data-money-field-paste-hint-value"]
  end

  test "a decimal field without a step keeps every decimal of the value" do
    builder = StyledFormBuilder.new(:trade, nil, self, {})
    field = Nokogiri::HTML.fragment(builder.decimal_field(:qty, label: "Quantity", value: 0.000063))

    assert_equal "0.000063", field.at("input[name='trade[qty]']")["value"]
    assert_equal "any", field.at("input[name='trade[qty]']")["step"]
  end

  # Saving the form unedited must not round a saved value to the step.
  test "a decimal field keeps a saved value's decimals beyond its step" do
    builder = StyledFormBuilder.new(:loan, nil, self, {})
    field = Nokogiri::HTML.fragment(builder.decimal_field(:insurance_rate, label: "Insurance", value: BigDecimal("0.1234"), step: 0.005))

    assert_equal "0.1234", field.at("input[name='loan[insurance_rate]']")["value"]
    assert_equal "4", field.at("[data-controller='money-field']")["data-money-field-min-precision-value"]

    rate = Nokogiri::HTML.fragment(builder.decimal_field(:rate, label: "Rate", value: "7.2525", step: 0.005))
    assert_equal "7.2525", rate.at("input[name='loan[rate]']")["value"]
    assert_equal "4", rate.at("[data-controller='money-field']")["data-money-field-min-precision-value"]
  end

  test "a decimal field is written with the language's decimal separator" do
    I18n.with_locale(:de) do
      builder = StyledFormBuilder.new(:loan, nil, self, {})
      field = Nokogiri::HTML.fragment(builder.decimal_field(:interest_rate, label: "Zins", value: 6, step: 0.005))

      # Written with a dot, which a submit without JavaScript reads right; the
      # field shows it with the comma once it connects.
      assert_equal "6.000", field.at("input[name='loan[interest_rate]']")["value"]
      assert_equal ",", field.at("[data-controller='money-field']")["data-money-field-separator-value"]
      assert_equal ".", field.at("[data-controller='money-field']")["data-money-field-delimiter-value"]
    end
  end

  # The amount parser reads only "." and ","; Persian writes "٫".
  test "a decimal field falls back to the dot where the language's separator cannot be parsed" do
    I18n.with_locale(:fa) do
      builder = StyledFormBuilder.new(:loan, nil, self, {})
      field = Nokogiri::HTML.fragment(builder.decimal_field(:interest_rate, label: "Rate", value: 6, step: 0.005))

      assert_equal "6.000", field.at("input[name='loan[interest_rate]']")["value"]
      assert_equal ".", field.at("[data-controller='money-field']")["data-money-field-separator-value"]
      assert_equal ",", field.at("[data-controller='money-field']")["data-money-field-delimiter-value"]
    end
  end

  # amount_decimals stops at 10 (enough for money); a decimal field keeps
  # every decimal, rounded as a decimal rather than through a float.
  test "a decimal field keeps more than ten decimals of a saved value" do
    builder = StyledFormBuilder.new(:trade, nil, self, {})
    field = Nokogiri::HTML.fragment(builder.decimal_field(:qty, label: "Quantity", value: BigDecimal("0.123456789012345678"), step: 0.005))

    assert_equal "0.123456789012345678", field.at("input[name='trade[qty]']")["value"]
    assert_equal "18", field.at("[data-controller='money-field']")["data-money-field-min-precision-value"]
  end

  # trades.qty is decimal(34,18); the money cap (99999999999999) does not apply.
  test "a decimal field without bounds is not held to the money cap" do
    builder = StyledFormBuilder.new(:trade, nil, self, {})
    field = Nokogiri::HTML.fragment(builder.decimal_field(:qty, label: "Quantity", value: 500_000_000_000_000))
    container = field.at("[data-controller='money-field']")

    assert_equal "500000000000000", field.at("input[name='trade[qty]']")["value"]
    assert_equal "9007199254740991", container["data-money-field-max-value"]
    assert_equal "-9007199254740991", container["data-money-field-min-value"]
  end

  # The server writes a dot, which a submit without JavaScript reads right
  # ("12,50" would be saved as 12); the field shows the comma once connected.
  test "a saved amount is written with a dot and its currency's separator for display" do
    builder = StyledFormBuilder.new(:entry, Entry.new(amount: 12.5, currency: "EUR"), self, {})
    field = Nokogiri::HTML.fragment(builder.money_field(:amount, label: "Amount"))

    assert_equal "12.50", field.at("input[name='entry[amount]']")["value"]
    assert_equal ",", field.at("[data-controller~='money-field']")["data-money-field-separator-value"]
  end

  test "a money field has the calculator unless the caller turns it off" do
    with = Nokogiri::HTML.fragment(money_builder.money_field(:amount, label: "Amount"))
    assert with.at("[data-money-field-target=toggle]"), "expected the calculator button"
    assert with.at("[data-money-field-target=operators]"), "expected the operator row"

    without = Nokogiri::HTML.fragment(money_builder.money_field(:amount, label: "Rate", calculator: false))
    assert without.at("[data-money-field-target=amount]"), "expected the amount input"
    assert_nil without.at("[data-money-field-target=toggle]")
    assert_nil without.at("[data-money-field-target=operators]")
    assert_nil without.at("[data-money-field-target=preview]")
    # The controller is told by the server, not only by a test's script.
    controller = without.at("[data-controller~=money-field]")
    assert_equal "false", controller["data-money-field-calculator-value"]
    refute_empty controller["data-money-field-rejected-number-hint-value"].to_s
  end

  test "a field without the calculator words its bounds as a number" do
    with = Nokogiri::HTML.fragment(money_builder.money_field(:amount, label: "Amount", min: 1, max: 9)).at("[data-controller~=money-field]")
    assert_equal "Enter an amount of at most 9.", with["data-money-field-max-message-value"]

    without = Nokogiri::HTML.fragment(money_builder.money_field(:amount, label: "Rate", calculator: false, min: 1, max: 9))
                            .at("[data-controller~=money-field]")
    assert_equal "Enter a number of at most 9.", without["data-money-field-max-message-value"]
    assert_equal "Enter a number of at least 1.", without["data-money-field-min-message-value"]
  end

  test "a money field rounds to the currency's precision by default" do
    usd = Money::Currency.new("USD")

    assert_equal "3.22", @builder.money_field_text(BigDecimal("3.224201"), usd)
    assert_equal "3.2242", @builder.money_field_text(BigDecimal("3.224201"), usd, precision: 4)
    assert_equal "0.00", @builder.money_field_text(0, usd)
    assert_nil @builder.money_field_text(nil, usd)
  end

  test "a step any money field keeps every stored decimal" do
    usd = Money::Currency.new("USD")

    assert_equal "3.224201", @builder.money_field_text(BigDecimal("3.224201"), usd, step: "any")
    assert_equal "150.00", @builder.money_field_text(BigDecimal("150"), usd, step: "any")
    assert_equal "-0.000002891", @builder.money_field_text(BigDecimal("-0.000002891"), usd, step: "any")
    assert_equal "1500", @builder.money_field_text(BigDecimal("1500"), Money::Currency.new("JPY"), step: "any")
    assert_equal "12.50", @builder.money_field_text(Money.new(12.5, "USD"), usd, step: "any")
    assert_equal "1.23", @builder.money_field_text(BigDecimal("1.23456"), usd, step: "any", precision: 2)
  end

  test "money_field_text rounds a fixed precision as a decimal and keeps min_precision" do
    usd = Money::Currency.new("USD")

    assert_equal "99999999999999.99", @builder.money_field_text(BigDecimal("99999999999999.99"), usd)
    assert_equal "0.13", @builder.money_field_text(BigDecimal("0.125"), usd)
    assert_equal "1.2346", @builder.money_field_text(BigDecimal("1.23456"), usd, min_precision: 4)
  end

  test "blank_zero leaves a zero money field empty" do
    usd = Money::Currency.new("USD")

    assert_nil @builder.money_field_text(BigDecimal("0"), usd, step: "any", blank_zero: true)
    assert_equal "9.95", @builder.money_field_text(BigDecimal("9.95"), usd, step: "any", blank_zero: true)
  end

  private
    def money_builder
      StyledFormBuilder.new(:transaction, Transaction.new, self, {})
    end
end
