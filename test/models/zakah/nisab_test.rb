require "test_helper"

class Zakah::NisabTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @currency = @user.family.primary_currency_code
    @day = Date.new(2026, 11, 20)
    @nisab = Zakah::Nisab.new(@user)
  end

  test "silver lower: the threshold is 595 g of silver" do
    price_per_gram("XAU", 100, on: @day - 1) # 85 g = 8,500
    price_per_gram("XAG", 1)   # 595 g = 595

    value = @nisab.on(@day)

    assert_equal money(8_500), value.gold
    assert_equal money(595), value.silver
    assert_equal money(595), value.threshold
    assert_equal :silver, value.basis
    assert_equal @day - 1, value.gold_quote_on
    assert_equal @day, value.silver_quote_on
    assert_equal [
      Zakah::Nisab::MetalValue.new(metal: :gold, per_gram: money(100), grams: 85, amount: value.gold, quoted_on: @day - 1),
      Zakah::Nisab::MetalValue.new(metal: :silver, per_gram: money(1), grams: 595, amount: value.silver, quoted_on: @day)
    ], value.metal_values
    assert_empty value.gaps
  end

  test "gold lower: the threshold is 85 g of gold" do
    price_per_gram("XAU", 5)  # 425
    price_per_gram("XAG", 1)  # 595

    value = @nisab.on(@day)

    assert_equal money(425), value.threshold
    assert_equal :gold, value.basis
  end

  test "exactly equal: the threshold is that amount, named after gold" do
    price_per_gram("XAU", 7)  # 595
    price_per_gram("XAG", 1)  # 595

    value = @nisab.on(@day)

    assert_equal money(595), value.threshold
    assert_equal :gold, value.basis
  end

  test "one metal missing: no threshold, its gap, and the other value still shown" do
    price_per_gram("XAU", 100)

    value = @nisab.on(@day)

    assert_nil value.threshold
    assert_nil value.basis
    assert_equal money(8_500), value.gold
    assert_nil value.silver
    assert_nil value.silver_quote_on
    silver = value.metal_values.find { |metal| metal.metal == :silver }
    assert_equal 595, silver.grams
    assert_nil silver.per_gram
    assert_nil silver.amount
    assert_nil silver.quoted_on
    assert_equal [ Zakah::Gap.new(reason: :missing_metal_quote, subject: :silver, on: @day) ], value.gaps
  end

  test "a gold-only madhab needs no silver price" do
    stub_basis(:gold)
    price_per_gram("XAU", 100)

    value = @nisab.on(@day)

    assert_equal money(8_500), value.threshold
    assert_equal :gold, value.basis
    assert_empty value.gaps
  end

  test "an unknown basis raises" do
    stub_basis(:platinum)
    price_per_gram("XAU", 100)

    assert_raises(ArgumentError) { @nisab.on(@day) }
  end

  test "a range with a gap in the middle, loading both metals in one query" do
    price_per_gram("XAU", 100, on: @day)
    price_per_gram("XAG", 1, on: @day)
    price_per_gram("XAU", 100, on: @day + 8)
    price_per_gram("XAG", 2, on: @day + 8)

    # The setting, the cache key's rate version and one price query.
    values = assert_queries_count(3) { @nisab.between(@day, @day + 9) }

    assert_equal (@day..@day + 9).to_a, values.keys
    assert_equal money(595), values[@day + 5].threshold
    assert_nil values[@day + 6].threshold
    assert_equal [ Zakah::Gap.new(reason: :missing_metal_quote, subject: :gold, on: @day + 6),
                   Zakah::Gap.new(reason: :missing_metal_quote, subject: :silver, on: @day + 6) ], values[@day + 6].gaps
    assert_equal money(1_190), values[@day + 9].threshold
  end

  test "on equals the matching day of between" do
    price_per_gram("XAU", 100)
    price_per_gram("XAG", 1)

    assert_equal @nisab.between(@day - 1, @day + 1).fetch(@day), @nisab.on(@day)
  end

  test "a new rate refreshes the cached value" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    price_per_gram("XAU", 100)

    assert_nil @nisab.on(@day).threshold

    price_per_gram("XAG", 1)

    assert_equal money(595), @nisab.on(@day).threshold
  end

  test "a cached value retains both metals' details without a price query" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    price_per_gram("XAU", 100)
    price_per_gram("XAG", 1)
    value = @nisab.on(@day)

    assert_no_queries_match(/"exchange_rates"."date", "exchange_rates"."rate"/) do
      assert_equal value, Zakah::Nisab.new(@user).on(@day)
    end
  end

  test "a family with no currency set gets the nisab in USD, like its net wealth" do
    @user.family.update_columns(currency: nil)
    @currency = "USD"
    price_per_gram("XAU", 100)
    price_per_gram("XAG", 1)

    value = Zakah::Nisab.new(@user.reload).on(@day)

    assert_equal "USD", @user.family.primary_currency_code
    assert_equal money(595), value.threshold
    assert_equal "USD", value.threshold.currency.iso_code
  end

  private
    def money(amount) = Money.new(amount, @currency)

    def price_per_gram(code, per_gram, on: @day)
      ExchangeRate.create!(from_currency: code, to_currency: @currency, date: on,
                           rate: Zakah::MetalPrice::TROY_OUNCE_GRAMS * per_gram)
    end

    def stub_basis(basis)
      ruling = Zakah::Ruling.new(value: { gold_grams: 85, silver_grams: 595, basis: basis }, sources: [])
      Zakah::Madhabs::Islamweb.any_instance.stubs(:nisab).returns(ruling)
    end
end
