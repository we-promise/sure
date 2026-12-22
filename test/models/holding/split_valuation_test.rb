require "test_helper"

# What a holder's history is worth across a split a price provider reports,
# with the prices, the split row and the rebuild all real. The provider's
# closes are restated for the split, as Yahoo's and Twelve Data's are.
class Holding::SplitValuationTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper, EntriesTestHelper, ProviderTestHelper

  setup do
    @security = Security.create!(ticker: "SPLT", name: "Splitting Co", exchange_operating_mic: "XNAS", country_code: "US")
    @start_date = 20.days.ago.to_date
    @ex_date = 10.days.ago.to_date
  end

  test "a linked holding keeps its value across a split when prices were stored before it" do
    account = linked_account(qty: 100)
    store_prices(before: 1000, after: 100, stored: :as_they_happened)

    import_split(numerator: 10, denominator: 1, close: 100, refetches: false)

    assert_steady_value account, 10_000, qty_before: 10, qty_after: 100
  end

  test "a linked holding keeps its value across a split when prices were stored after it" do
    account = linked_account(qty: 100)
    store_prices(before: 100, after: 100, stored: :today)

    import_split(numerator: 10, denominator: 1, close: 100, refetches: true)

    assert_equal 1000, price_on(@ex_date - 1)
    assert_steady_value account, 10_000, qty_before: 10, qty_after: 100
  end

  test "a linked holding keeps its value across a reverse split when prices were stored before it" do
    account = linked_account(qty: 10)
    store_prices(before: 10, after: 100, stored: :as_they_happened)

    import_split(numerator: 1, denominator: 10, close: 100, refetches: false)

    assert_steady_value account, 1000, qty_before: 100, qty_after: 10
  end

  test "a linked holding keeps its value across a reverse split when prices were stored after it" do
    account = linked_account(qty: 10)
    store_prices(before: 100, after: 100, stored: :today)

    import_split(numerator: 1, denominator: 10, close: 100, refetches: true)

    assert_equal 10, price_on(@ex_date - 1)
    assert_steady_value account, 1000, qty_before: 100, qty_after: 10
  end

  test "a holding built from trades keeps its value across a split when prices were stored after it" do
    account = investment_account
    create_trade(@security, account: account, qty: 10, date: @start_date, price: 1000)
    store_prices(before: 100, after: 100, stored: :today)

    import_split(numerator: 10, denominator: 1, close: 100, refetches: true)

    assert_steady_value account, 10_000, qty_before: 10, qty_after: 100
  end

  test "prices fetched again after the split is recorded stay as traded" do
    account = linked_account(qty: 100)
    store_prices(before: 100, after: 100, stored: :today)
    import_split(numerator: 10, denominator: 1, close: 100, refetches: true)

    @security.import_provider_prices(start_date: @start_date, end_date: Date.current, clear_cache: true)

    assert_equal 1000, price_on(@ex_date - 1)
    assert_equal 100, price_on(@ex_date)
    assert_steady_value account, 10_000, qty_before: 10, qty_after: 100
  end

  private
    def investment_account
      families(:empty).accounts.create!(name: "Brokerage", balance: 10_000, cash_balance: 0, currency: "USD", accountable: Investment.new)
    end

    def linked_account(qty:)
      account = investment_account
      provider_link = AccountProvider.create!(account: account, provider: plaid_accounts(:one))
      create_trade(@security, account: account, qty: 0.0001, date: @start_date, price: 1)
      account.holdings.create!(
        security: @security, date: Date.current, qty: qty, price: 100, amount: qty * 100, currency: "USD", account_provider_id: provider_link.id
      )
      account.reload
    end

    def store_prices(before:, after:, stored:)
      (@start_date..Date.current).each do |date|
        written_at = stored == :today ? Time.current : date.end_of_day
        @security.prices.create!(date: date, price: date < @ex_date ? before : after, currency: "USD", updated_at: written_at)
      end
    end

    # The provider quotes `close` on every day, before and after the split.
    def import_split(numerator:, denominator:, close:, refetches:)
      quotes = ((@start_date - 10)..Date.current).map do |date|
        Provider::SecurityConcept::Price.new(symbol: "SPLT", date: date, price: close, currency: "USD", exchange_operating_mic: "XNAS")
      end
      split = Provider::SecurityConcept::Split.new(
        symbol: "SPLT", ex_date: @ex_date, numerator: numerator, denominator: denominator, exchange_operating_mic: "XNAS"
      )
      provider = mock("price provider")
      provider.stubs(supports_splits?: true, split_adjusted_prices?: true, class: Provider::YahooFinance)
      provider.stubs(:fetch_security_splits).returns(provider_success_response([ split ]))
      provider.stubs(:fetch_security_prices).returns(provider_success_response(quotes)) if refetches
      @security.stubs(:price_data_provider).returns(provider)

      perform_enqueued_jobs only: SecuritySplitRematerializeJob do
        assert_equal 1, @security.import_provider_splits(start_date: @start_date, end_date: Date.current)
      end
    end

    def price_on(date)
      @security.prices.find_by!(date: date).price
    end

    def assert_steady_value(account, value, qty_before:, qty_after:)
      day_before, ex_day = [ @ex_date - 1, @ex_date ].map { |date| account.holdings.find_by!(security: @security, date: date) }

      assert_in_delta qty_before, day_before.qty, 0.001
      assert_in_delta qty_after, ex_day.qty, 0.001
      assert_in_delta value, day_before.amount, value * 0.001
      assert_in_delta value, ex_day.amount, value * 0.001
    end
end
