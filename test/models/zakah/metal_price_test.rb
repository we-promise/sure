require "test_helper"
require "ostruct"

class Zakah::MetalPriceTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @currency = @family.primary_currency_code
    @today = Date.new(2026, 12, 4)
    @prices = Zakah::MetalPrice.new(@family, today: @today)
    @day = Date.new(2026, 11, 20)
  end

  test "an exact-date quote, per gram" do
    rate("XAU", @day, "2799.312912") # 90 per gram

    quote = @prices.on(:gold, @day)

    assert_equal Money.new(90, @currency), quote.per_gram
    assert_equal @day, quote.quoted_on
    assert_empty quote.gaps
  end

  test "a quote five days older than the date is used" do
    rate("XAG", @day - 5, 31.1034768)

    quote = @prices.on(:silver, @day)

    assert_equal Money.new(1, @currency), quote.per_gram
    assert_equal @day - 5, quote.quoted_on
  end

  test "the newest quote on or before the date wins" do
    rate("XAU", @day - 3, 3000)
    rate("XAU", @day - 1, 3110.34768)

    assert_equal Money.new(100, @currency), @prices.on(:gold, @day).per_gram
  end

  test "a quote six days older than the date is a gap" do
    rate("XAU", @day - 6, 3000)

    assert_missing @prices.on(:gold, @day), :gold, @day
  end

  test "a quote dated after the date is never used" do
    rate("XAU", @day + 1, 3000)

    assert_missing @prices.on(:gold, @day), :gold, @day
  end

  test "a rate into another currency is not a quote" do
    other = @currency == "EUR" ? "GBP" : "EUR"
    rate("XAU", @day, 3000, to: other)

    assert_missing @prices.on(:gold, @day), :gold, @day
  end

  test "past dates never ask the provider" do
    ExchangeRate.expects(:find_or_fetch_rate).never

    assert_missing @prices.on(:gold, @day), :gold, @day
  end

  test "today's missing price is fetched once and used" do
    ExchangeRate.expects(:find_or_fetch_rate).with(from: "XAU", to: @currency, date: @today).once
      .returns(OpenStruct.new(date: @today - 1, rate: BigDecimal("3110.34768")))

    first = @prices.on(:gold, @today)
    second = @prices.on(:gold, @today)

    assert_equal Money.new(100, @currency), first.per_gram
    assert_equal @today - 1, first.quoted_on
    assert_equal first, second
  end

  test "a stored recent price today needs no fetch" do
    rate("XAU", @today - 2, 3000)
    ExchangeRate.expects(:find_or_fetch_rate).never

    assert_equal @today - 2, @prices.on(:gold, @today).quoted_on
  end

  test "a fetched price older than the limit is still a gap" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(OpenStruct.new(date: @today - 6, rate: BigDecimal("3000")))

    assert_missing @prices.on(:gold, @today), :gold, @today
  end

  test "a provider error is a gap and a debug log entry, not an exception" do
    ExchangeRate.expects(:find_or_fetch_rate).once.raises(Faraday::TimeoutError, "timed out")

    assert_difference("DebugLogEntry.count", 1) do
      assert_missing @prices.on(:gold, @today), :gold, @today
      assert_missing @prices.on(:gold, @today), :gold, @today
    end
    entry = DebugLogEntry.order(:created_at).last
    assert_equal @family, entry.family
    assert_equal "zakah_metal_price", entry.source
    assert_equal "XAU/#{@currency}", entry.metadata["pair"]
  end

  test "no quote from the provider is a gap and a debug log entry" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    assert_difference("DebugLogEntry.count", 1) { assert_missing @prices.on(:silver, @today), :silver, @today }
  end

  test "between reads a range in one query, with each day's quote and gaps" do
    rate("XAU", @day, 3000)
    rate("XAU", @day + 8, 3100)

    quotes = assert_queries_count(1) { @prices.between(:gold, @day, @day + 9) }

    assert_equal (@day..@day + 9).to_a, quotes.keys
    assert_equal [ @day ] * 6, (@day..@day + 5).map { |date| quotes[date].quoted_on }
    assert_missing quotes[@day + 6], :gold, @day + 6
    assert_missing quotes[@day + 7], :gold, @day + 7
    assert_equal @day + 8, quotes[@day + 9].quoted_on
  end

  test "between uses a quote from before the range" do
    rate("XAG", @day - 2, 30)

    assert_equal @day - 2, @prices.between(:silver, @day, @day + 1).fetch(@day + 1).quoted_on
  end

  test "all_on lists every metal" do
    assert_equal %i[gold silver], @prices.all_on(@day).map(&:metal)
  end

  test "the quote age comes from the zakah configuration" do
    Rails.configuration.x.zakah.stubs(:max_quote_age_days).returns(1)
    rate("XAU", @day - 2, 3000)

    assert_missing @prices.on(:gold, @day), :gold, @day
  end

  private
    def rate(code, date, value, to: @currency)
      ExchangeRate.create!(from_currency: code, to_currency: to, date: date, rate: value)
    end

    def assert_missing(quote, metal, date)
      assert_nil quote.per_gram
      assert_nil quote.quoted_on
      assert_equal [ Zakah::Gap.new(reason: :missing_metal_quote, subject: metal, on: date) ], quote.gaps
    end
end
