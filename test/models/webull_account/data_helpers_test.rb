# frozen_string_literal: true

require "test_helper"

class WebullAccount::DataHelpersTest < ActiveSupport::TestCase
  class TestHelper
    include WebullAccount::DataHelpers

    public :parse_decimal, :parse_date, :resolve_security, :extract_currency
  end

  setup do
    @helper = TestHelper.new
  end

  test "parse_decimal returns nil for nil input" do
    assert_nil @helper.parse_decimal(nil)
  end

  test "parse_decimal parses string to BigDecimal" do
    result = @helper.parse_decimal("123.45")
    assert_instance_of BigDecimal, result
    assert_equal BigDecimal("123.45"), result
  end

  test "parse_decimal handles integer input" do
    result = @helper.parse_decimal(100)
    assert_instance_of BigDecimal, result
    assert_equal BigDecimal("100"), result
  end

  test "parse_decimal handles float input" do
    result = @helper.parse_decimal(99.99)
    assert_instance_of BigDecimal, result
    assert_in_delta 99.99, result.to_f, 0.001
  end

  test "parse_decimal returns BigDecimal unchanged" do
    input = BigDecimal("50.25")
    result = @helper.parse_decimal(input)
    assert_equal input, result
  end

  test "parse_decimal returns nil for invalid string" do
    assert_nil @helper.parse_decimal("not a number")
  end

  test "parse_date returns nil for nil input" do
    assert_nil @helper.parse_date(nil)
  end

  test "parse_date returns Date unchanged" do
    input = Date.new(2024, 6, 15)
    result = @helper.parse_date(input)
    assert_equal input, result
  end

  test "parse_date parses ISO date string" do
    result = @helper.parse_date("2024-06-15")
    assert_instance_of Date, result
    assert_equal Date.new(2024, 6, 15), result
  end

  test "parse_date parses datetime string to date" do
    result = @helper.parse_date("2024-06-15T10:30:00Z")
    assert_instance_of Date, result
    assert_equal Date.new(2024, 6, 15), result
  end

  test "parse_date converts Time to Date" do
    input = Time.zone.parse("2024-06-15 10:30:00")
    result = @helper.parse_date(input)
    assert_instance_of Date, result
    assert_equal Date.new(2024, 6, 15), result
  end

  test "parse_date returns nil for invalid string" do
    assert_nil @helper.parse_date("not a date")
  end

  test "extract_currency returns fallback for nil currency" do
    result = @helper.extract_currency({}, fallback: "USD")
    assert_equal "USD", result
  end

  test "extract_currency extracts string currency" do
    result = @helper.extract_currency({ currency: "cad" })
    assert_equal "CAD", result
  end

  test "extract_currency extracts currency from hash with code key" do
    result = @helper.extract_currency({ currency: { code: "EUR" } })
    assert_equal "EUR", result
  end

  test "extract_currency handles indifferent access" do
    result = @helper.extract_currency({ "currency" => { "code" => "GBP" } })
    assert_equal "GBP", result
  end

  test "resolve_security returns nil for blank ticker" do
    assert_nil @helper.resolve_security("")
    assert_nil @helper.resolve_security("   ")
    assert_nil @helper.resolve_security(nil)
  end

  test "resolve_security prefers the US listing of a ticker" do
    Security.create!(ticker: "WBTEST", name: "Foreign Listing", exchange_operating_mic: "XTSE", country_code: "CA")
    us = Security.create!(ticker: "WBTEST", name: "US Listing", exchange_operating_mic: "XNYS", country_code: "US")

    assert_equal us, @helper.resolve_security("wbtest")
  end

  test "resolve_security keeps a ticker offline rather than take another ticker" do
    Security::Resolver.any_instance.stubs(:resolve).returns(Security.create!(ticker: "WBCLOSEX", name: "Close Match", country_code: "US"))

    result = @helper.resolve_security("WBCLOSE")

    assert_equal "WBCLOSE", result.ticker
    assert result.offline?
    assert_equal "US", result.country_code
  end

  test "resolve_security keeps a ticker offline rather than take a foreign listing" do
    Security::Resolver.any_instance.stubs(:resolve).returns(Security.create!(ticker: "WBFOREIGN", name: "Foreign", exchange_operating_mic: "XTSE"))

    result = @helper.resolve_security("WBFOREIGN")

    assert_nil result.exchange_operating_mic
    assert result.offline?
  end

  test "resolve_security does not take a foreign listing tagged US" do
    Security::Resolver.any_instance.stubs(:resolve).returns(Security.create!(ticker: "WBTAGGED", name: "Tagged", exchange_operating_mic: "XTSE", country_code: "US"))

    result = @helper.resolve_security("WBTAGGED")

    assert_nil result.exchange_operating_mic
    assert result.offline?
  end

  test "resolve_security skips a ticker whose only blank-exchange security is foreign" do
    foreign = Security.create!(ticker: "WBBLANK", name: "Foreign", country_code: "CA")
    Security::Resolver.any_instance.stubs(:resolve).returns(foreign)

    assert_difference -> { DebugLogEntry.where(provider_key: "webull", category: "security_resolution").count }, 1 do
      assert_nil @helper.resolve_security("WBBLANK")
    end
    assert_equal "CA", foreign.reload.country_code
  end

  test "resolve_security checks the country of a row another sync created first" do
    Security::Resolver.any_instance.stubs(:resolve).returns(Security.create!(ticker: "WBRACEX", name: "Other", country_code: "US"))
    Security.create!(ticker: "WBRACE", name: "Foreign", country_code: "CA")
    racing = Security.new(ticker: "WBRACE")
    racing.stubs(:save!).raises(ActiveRecord::RecordNotUnique)
    Security.stubs(:find_or_initialize_by_ticker_and_exchange).returns(racing)

    assert_nil @helper.resolve_security("WBRACE")
  end

  test "resolve_security names a new security from Webull" do
    result = @helper.resolve_security("WBNEW", name: "Webull Test Co")

    assert_equal "WBNEW", result.ticker
    assert_equal "Webull Test Co", result.name
  end
end
