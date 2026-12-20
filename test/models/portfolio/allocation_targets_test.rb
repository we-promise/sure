require "test_helper"

class Portfolio::AllocationTargetsTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "weights that sum to 100 are accepted, and 99 is refused" do
    assert targets(equity: 60, fixed_income: 40).valid?

    refused = targets(equity: 60, fixed_income: 39)

    assert_not refused.valid?
    assert refused.errors.added?(:weights, :total, total: "99")
  end

  test "a class outside Security::ASSET_CLASSES is refused" do
    refused = targets(equity: 60, unclassified: 40)

    assert_not refused.valid?
    assert refused.errors.added?(:weights, :unknown_class, class_name: "unclassified")
  end

  test "a liquidity target is accepted" do
    assert targets(equity: 90, liquidity: 10).valid?
  end

  # A negative weight can balance an over-100 one, so the sum alone lets both through.
  test "a weight outside 0 to 100 is refused even when the weights sum to 100" do
    refused = targets(equity: 110, fixed_income: -10)

    assert_not refused.valid?
    assert refused.errors.added?(:weights, :out_of_range, class_name: "equity")
    assert refused.errors.added?(:weights, :out_of_range, class_name: "fixed_income")
    assert targets(equity: 100, fixed_income: 0).valid?, "0 and 100 are inside the range"
  end

  test "a weight that is not a number is refused" do
    refused = targets(equity: "sixty", fixed_income: 40)

    assert_not refused.valid?
    assert refused.errors.added?(:weights, :out_of_range, class_name: "equity")
  end

  # BigDecimal parses both strings into non-finite values that no range or
  # sum check can compare or store.
  test "an Infinity or NaN weight or band is refused, not raised" do
    %w[Infinity -Infinity NaN].each do |value|
      weight = targets(equity: value, fixed_income: 40)
      band = targets(band: value)

      assert_not weight.valid?, "weight #{value}"
      assert weight.errors.added?(:weights, :out_of_range, class_name: "equity"), "weight #{value}"
      assert_not band.valid?, "band #{value}"
    end
  end

  test "the band runs from 0 to 50 points" do
    assert targets(band: 0).valid?
    assert targets(band: 50).valid?
    assert_not targets(band: 50.01).valid?
    assert_not targets(band: -0.01).valid?
    assert_not targets(band: "wide").valid?
  end

  test "every preset sums to 100 over asset classes" do
    Portfolio::AllocationTargets::PRESETS.each_key do |name|
      preset = Portfolio::AllocationTargets.preset(name)

      assert preset.valid?, "#{name}: #{preset.errors.full_messages.to_sentence}"
      assert_equal 100, preset.weights.values.sum, name
    end
  end

  test "saved targets read back as they were saved" do
    assert targets(equity: 62.5, fixed_income: 37.5, band: 3).save_for(@user)

    read = Portfolio::AllocationTargets.for(@user.reload)

    assert_equal({ "equity" => 62.5, "fixed_income" => 37.5 }, read.weights)
    assert_equal 3, read.band
    assert read.set?
  end

  test "decimal targets and band remain exact and valid after saving and reloading" do
    original = targets(equity: "78.20469119198156", fixed_income: "11.93505643692356",
                       liquidity: "9.86025237109488", band: "3.1234567890123456789")
    assert original.valid?

    2.times do
      assert original.save_for(@user)
      loaded = Portfolio::AllocationTargets.for(@user.reload)

      assert loaded.valid?, loaded.errors.full_messages.to_sentence
      assert_equal original.weights, loaded.weights
      assert_equal original.band, loaded.band
      assert_equal 100, loaded.weights.values.sum
      original = loaded
    end
  end

  test "existing numeric target preferences remain readable" do
    @user.update_columns(preferences: { "portfolio_allocation_targets" => {
      "weights" => { "equity" => 62.5, "fixed_income" => 37.5 }, "band" => 2.5
    } })

    loaded = Portfolio::AllocationTargets.for(@user.reload)

    assert loaded.valid?
    assert_equal({ "equity" => 62.5, "fixed_income" => 37.5 }, loaded.weights)
    assert_equal 2.5, loaded.band
  end

  test "a user with no saved targets has none set" do
    @user.update_columns(preferences: {})

    read = Portfolio::AllocationTargets.for(@user)

    assert_not read.set?
    assert_equal Portfolio::AllocationTargets::DEFAULT_BAND, read.band
  end

  test "a stored value that is not a hash reads as no targets" do
    @user.update_columns(preferences: { "portfolio_allocation_targets" => "corrupt" })

    assert_not Portfolio::AllocationTargets.for(@user).set?
  end

  test "invalid targets are not saved" do
    @user.update_columns(preferences: {})

    assert_not targets(equity: 60, fixed_income: 39).save_for(@user)
    assert_nil @user.reload.preferences["portfolio_allocation_targets"]
  end

  # The fixture starts with a non-default order and the preview flag on, so a
  # writer that replaced `preferences` wholesale would drop both.
  test "saving targets keeps the section order and the preview flag" do
    order = Portfolio::SectionRegistry::KEYS.reverse
    @user.update_columns(preferences: { "portfolio_section_order" => order, "preview_features_enabled" => true })

    targets(equity: 60, fixed_income: 40).save_for(@user)
    @user.reload

    assert_equal order, @user.section_order("portfolio")
    assert @user.preview_features_enabled?
    assert_equal({ "equity" => 60, "fixed_income" => 40 }, @user.preferences.dig("portfolio_allocation_targets", "weights"))
  end

  test "a later section-preferences write keeps the targets" do
    targets(equity: 60, fixed_income: 40).save_for(@user)

    @user.update_section_preferences("portfolio", order: Portfolio::SectionRegistry::KEYS.reverse)

    assert_equal({ "equity" => 60, "fixed_income" => 40 }, Portfolio::AllocationTargets.for(@user.reload).weights)
  end

  private
    def targets(band: 5, **weights)
      weights = { equity: 60, fixed_income: 40 } if weights.empty?
      Portfolio::AllocationTargets.new(weights: weights, band: band)
    end
end
