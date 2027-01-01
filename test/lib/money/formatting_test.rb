require "test_helper"

class Money::FormattingTest < ActiveSupport::TestCase
  CURRENCIES = %w[USD EUR JPY KWD CAD MXN BRL GBP INR PLN HUF CHF].freeze
  AMOUNTS = %w[
    0 0.004 -0.004 0.005 -0.005 0.0049 1 -1 12.345 -12.345 999.995 -999.995
    1234.5 -1234.5 1000000 -1234567.891 123456789012.346
  ].map { BigDecimal(_1) }.freeze
  OPTIONS = [ { precision: 0 }, { precision: 4 }, { unit: "" }, { format: "%n %u" }, { signify_positive: true } ].freeze

  test "formats exactly like number_to_currency in every locale" do
    I18n.available_locales.each do |locale|
      I18n.with_locale(locale) do
        CURRENCIES.each do |currency|
          AMOUNTS.each { |amount| assert_same_as_number_to_currency Money.new(amount, currency), locale }
        end

        OPTIONS.each do |options|
          [ BigDecimal("-0.005"), BigDecimal("-1234.5") ].each do |amount|
            assert_same_as_number_to_currency Money.new(amount, "EUR"), locale, options
          end
        end
      end
    end
  end

  test "an explicit locale keeps the current locale's number settings" do
    money = Money.new(BigDecimal("-1234.5"), "EUR")

    I18n.with_locale(:en) do
      expected = ActiveSupport::NumberHelper.number_to_currency(money.amount, money.format_options(:de))
      assert_equal expected, money.format(locale: :de)
    end
  end

  test "EUR in en-IE uses English grouping, not the currency's European punctuation" do
    money = Money.new(BigDecimal("1234.5"), "EUR")

    I18n.with_locale(:"en-IE") do
      assert_equal ",", money.format_options(:"en-IE")[:delimiter]
      assert_equal ".", money.format_options(:"en-IE")[:separator]
      assert_equal "€1,234.50", money.format
    end
  end

  test "PYG groups thousands with dots, as written in Paraguay" do
    currency = Money::Currency.new("PYG")
    assert_equal ",", currency.separator
    assert_equal ".", currency.delimiter

    I18n.with_locale(:en) do
      assert_equal "₲150.000.000", Money.new(150_000_000, "PYG").format
    end
  end

  test "currencies with an Arabic symbol put a space between the amount and the symbol" do
    currencies = Money::Currency.all_instances.select { |currency| currency.symbol.match?(/\p{Arabic}/) }
    assert_includes currencies.map(&:iso_code), "SAR"

    I18n.with_locale(:en) do
      currencies.each do |currency|
        assert_equal "1,234.50 #{currency.symbol}", Money.new(BigDecimal("1234.5"), currency.iso_code).format(precision: 2, delimiter: ",", separator: "."), currency.iso_code
      end

      assert_equal "1,234.50 ر.س", Money.new(BigDecimal("1234.5"), "SAR").format
      assert_equal "-1,234.500 د.ك", Money.new(BigDecimal("-1234.5"), "KWD").format
    end
  end

  test "plain formatting does not go through number_to_currency" do
    money = Money.new(BigDecimal("1234.5"), "USD")
    money.expects(:number_to_currency).never

    assert_equal "$1,234.50", money.format
  end

  test "formats DKK with symbol after for Danish locale" do
    assert_includes Money::Formatting::EUROPEAN_SYMBOL_AFTER, :da

    I18n.with_locale(:da) do
      assert_equal "1.234,56 kr.", Money.new(BigDecimal("1234.56"), "DKK").format
    end
  end

  private
    def assert_same_as_number_to_currency(money, locale, options = {})
      expected = ActiveSupport::NumberHelper.number_to_currency(money.amount, money.format_options(locale).merge(options))
      assert_equal expected, money.format(options), "#{locale} #{money.currency.iso_code} #{money.amount.to_s("F")} #{options}"
    end
end
