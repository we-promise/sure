require "test_helper"

class BondPositionTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = @family.accounts.create!(
      accountable: Investment.new(subtype: "brokerage"),
      name: "Bonds",
      balance: 0,
      currency: "USD"
    )
    @exempt_account = @family.accounts.create!(
      accountable: Investment.new(subtype: "roth_ira"),
      name: "Roth IRA Bonds",
      balance: 0,
      currency: "USD"
    )
  end

  test "auto-assigns maturity date from purchase date and term" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2026, 1, 15),
      term_months: 3,
      amount: 1000,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      interest_rate: 5.0,
      maturity_date: nil
    )

    position.valid?

    assert_equal Date.new(2026, 4, 15), position.maturity_date
  end

  test "recomputes maturity date when term changes" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2026, 1, 15),
      term_months: 3,
      amount: 1000,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      interest_rate: 5.0
    )

    assert_equal Date.new(2026, 4, 15), position.maturity_date

    position.update!(term_months: 6)

    assert_equal Date.new(2026, 7, 15), position.reload.maturity_date
  end

  test "requires positive principal and term" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      term_months: 0,
      amount: 0,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )

    assert_not position.valid?
    assert_includes position.errors[:amount], "must be greater than 0"
    assert_includes position.errors[:term_months], "must be greater than 0"
  end

  test "carries its own subtype and rate fields" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1000,
      term_months: 12,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      interest_rate: 4.0
    )

    assert position.valid?
    assert_equal "other", position.subtype
    assert_equal "fixed", position.rate_type
    assert_equal "at_maturity", position.coupon_frequency
  end

  test "create_purchase_entry! creates and attaches entry with bond metadata" do
    # Without auto-close, attaching the purchase can't also settle the position
    # once the run date passes its maturity.
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2026, 2, 1),
      amount: 1000,
      term_months: 12,
      interest_rate: 4.0,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: false
    )

    assert_difference [ "Entry.count", "Transaction.count" ], 1 do
      position.create_purchase_entry!
    end

    position.reload
    assert_not_nil position.entry
    assert_equal Date.new(2026, 2, 1), position.entry.date
    assert_equal 1000.to_d, position.entry.amount
    assert_equal position.id, position.entry.entryable.extra["bond_lot_id"]
    assert_equal "other", position.entry.entryable.extra["bond_subtype"]
    assert_equal 12, position.entry.entryable.extra["bond_term_months"]
    assert_equal 4.0.to_d, position.entry.entryable.extra["bond_interest_rate"].to_d
  end

  test "create_purchase_entry! is idempotent when entry already exists" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2026, 2, 1),
      amount: 1000,
      term_months: 12,
      interest_rate: 4.0,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )

    first_entry = position.create_purchase_entry!

    assert_no_difference [ "Entry.count", "Transaction.count" ] do
      second_entry = position.create_purchase_entry!
      assert_equal first_entry.id, second_entry.id
    end
  end

  test "update_purchase_entry! updates entry and preserves unrelated extra fields" do
    entry_record = @account.entries.create!(
      date: Date.new(2026, 2, 1),
      name: "Bond purchase",
      amount: 1000,
      currency: @account.currency,
      entryable: Transaction.new(kind: :funds_movement, extra: { "custom" => "keep" })
    )

    position = @account.bond_positions.create!(
      purchased_on: Date.new(2026, 2, 1),
      amount: 1000,
      term_months: 12,
      interest_rate: 4.0,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      entry: entry_record
    )

    position.update!(
      purchased_on: Date.new(2026, 2, 15),
      amount: 1200,
      term_months: 24,
      interest_rate: 4.5,
      subtype: "other_bond"
    )
    position.update_purchase_entry!

    entry_record.reload
    assert_equal Date.new(2026, 2, 15), entry_record.date
    assert_equal 1200.to_d, entry_record.amount
    assert_equal "keep", entry_record.entryable.extra["custom"]
    assert_equal position.id, entry_record.entryable.extra["bond_lot_id"]
    assert_equal "other", entry_record.entryable.extra["bond_subtype"]
    assert_equal 24, entry_record.entryable.extra["bond_term_months"]
    assert_equal 4.5.to_d, entry_record.entryable.extra["bond_interest_rate"].to_d
  end

  test "calculates total return from elapsed time and annual rate" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2026, 1, 1),
      maturity_date: Date.new(2027, 1, 1),
      term_months: 12,
      amount: 1000,
      interest_rate: 10,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )

    current_value = position.estimated_current_value(on: Date.new(2026, 7, 1))
    total_return = position.total_return_amount(on: Date.new(2026, 7, 1))
    total_return_percent = position.total_return_percent(on: Date.new(2026, 7, 1))

    assert_in_delta 1049.59, current_value.to_f, 0.2
    assert_in_delta 49.59, total_return.to_f, 0.2
    assert_in_delta 4.959, total_return_percent.to_f, 0.05
  end

  test "builds capitalization history events" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      maturity_date: Date.new(2026, 1, 1),
      term_months: 48,
      amount: 1000,
      interest_rate: 10,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )

    history = position.capitalization_history(on: Date.new(2025, 1, 1))

    assert_equal 1, history.size
    assert_equal 1, history.first[:period_number]
    assert history.first[:interest_earned].positive?
    assert history.first[:capitalized]
    assert_not history.first[:partial_period]
  end

  test "capitalization history marks full coupon periods and a period cut short by today" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      term_months: 120,
      amount: 1000,
      interest_rate: 4,
      subtype: "fixed_coupon",
      rate_type: "fixed",
      coupon_frequency: "semi_annual"
    )

    history = position.capitalization_history(on: Date.new(2025, 3, 1))

    assert_equal [ false, false, true ], history.map { |event| event[:partial_period] }
    assert history.none? { |event| event[:capitalized] }, "a bond paying coupons does not capitalize interest"
    assert_equal Date.new(2025, 3, 1), history.last[:end_on]
  end

  test "total return caps accrual at maturity date" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2026, 1, 1),
      maturity_date: Date.new(2026, 7, 1),
      term_months: 6,
      amount: 1000,
      interest_rate: 12,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )

    value_at_maturity = position.estimated_current_value(on: Date.new(2026, 7, 1))
    value_after_maturity = position.estimated_current_value(on: Date.new(2026, 12, 31))

    assert_in_delta value_at_maturity.to_f, value_after_maturity.to_f, 0.001
  end

  test "uses EOD inflation-linked setup after first year" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      term_months: 120,
      amount: 1000,
      subtype: "eod",
      first_period_rate: 7.0,
      inflation_margin: 1.5,
      inflation_rate_assumption: 4.0,
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    current_value = position.estimated_current_value(on: Date.new(2026, 1, 1))

    assert current_value > 1000
  end

  test "does not require term_months for EOD because product defaults set it" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1000,
      subtype: "eod",
      rate_type: "variable",
      coupon_frequency: "at_maturity",
      first_period_rate: 6.0,
      inflation_margin: 1.5,
      inflation_rate_assumption: 4.0,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.current,
      cpi_lag_months: 2
    )

    assert position.valid?
    assert_equal 120, position.term_months
  end

  test "requires inflation-linked fields only for EOD and ROD" do
    eod_position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1000,
      subtype: "eod",
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    assert_not eod_position.valid?
    assert_includes eod_position.errors[:first_period_rate], "can't be blank"
    assert_includes eod_position.errors[:inflation_margin], "can't be blank"
    assert_not_includes eod_position.errors[:interest_rate], "can't be blank"

    other_position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1000,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      term_months: 12,
      interest_rate: 4.5
    )

    assert other_position.valid?
  end

  test "requires interest_rate for Other Bond" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1000,
      subtype: "other_bond",
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      term_months: 12,
      interest_rate: nil
    )

    assert_not position.valid?
    assert_includes position.errors[:interest_rate], "can't be blank"
  end

  test "uses manual inflation assumption after the first year" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "eod",
      first_period_rate: 7.0,
      inflation_margin: 1.5,
      inflation_rate_assumption: 5.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 1, 1),
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    value = position.estimated_current_value(on: Date.new(2026, 1, 1))

    assert_in_delta 1139.55, value.to_f, 1.0
  end

  test "does not require first period rate for late-purchase inflation linked position" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2026, 2, 1),
      amount: 1000,
      subtype: "inflation_linked",
      term_months: 48,
      first_period_rate: nil,
      inflation_margin: 1.0,
      inflation_rate_assumption: 3.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 1, 1),
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    assert position.valid?
    assert_not position.needs_first_period_rate?
  end

  test "coupon_amount_per_period computes value for periodic coupon bonds" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1200,
      subtype: "fixed_coupon",
      term_months: 24,
      interest_rate: 6,
      rate_type: "fixed",
      coupon_frequency: "semi_annual"
    )

    coupon = position.coupon_amount_per_period

    assert_in_delta 36.0, coupon.amount.to_f, 0.001
  end

  test "coupon_amount_per_period supports all periodic frequencies" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1200,
      subtype: "fixed_coupon",
      term_months: 24,
      interest_rate: 6,
      rate_type: "fixed"
    )

    {
      "monthly" => 6.0,
      "quarterly" => 18.0,
      "semi_annual" => 36.0,
      "annual" => 72.0
    }.each do |frequency, expected_amount|
      position.coupon_frequency = frequency
      coupon = position.coupon_amount_per_period
      assert_in_delta expected_amount, coupon.amount.to_f, 0.001
    end

    position.coupon_frequency = "at_maturity"
    assert_nil position.coupon_amount_per_period
  end

  test "coupon_amount_per_period uses dynamic rate for inflation-linked periodic bond" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      issue_date: Date.new(2024, 1, 1),
      amount: 1200,
      subtype: "inflation_linked",
      term_months: 120,
      coupon_frequency: "semi_annual",
      first_period_rate: 4.0,
      inflation_margin: 2.0,
      inflation_rate_assumption: 3.0,
      cpi_lag_months: 2,
      units: 12,
      nominal_per_unit: 100,
      rate_type: "variable"
    )

    coupon = position.coupon_amount_per_period(on: Date.new(2026, 3, 31))

    # Year 2+ annual rate = inflation assumption (3.0) + margin (2.0) = 5.0%
    # Semi-annual coupon for 1200 principal = 1200 * 5% / 2 = 30.0
    assert_in_delta 30.0, coupon.amount.to_f, 0.001
  end

  test "estimated_current_value for periodic coupon bond retains paid coupons in value" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      maturity_date: Date.new(2025, 1, 1),
      term_months: 12,
      amount: 1000,
      interest_rate: 12,
      subtype: "fixed_coupon",
      rate_type: "fixed",
      coupon_frequency: "semi_annual"
    )

    # Periodic coupons are retained (simple interest) rather than dropped at each
    # coupon date — otherwise the paid coupon would vanish from holdings/returns
    # with no offsetting cash entry. 8 months of 12%/yr on 1000 ≈ 80.
    value = position.estimated_current_value(on: Date.new(2024, 9, 1))
    assert_in_delta 1080.0, value.to_f, 0.5

    # At maturity: full year of simple 12% = 120.
    at_maturity = position.estimated_current_value(on: Date.new(2025, 1, 1))
    assert_in_delta 1120.0, at_maturity.to_f, 0.5
  end

  test "periodic coupon bond value never drops over its life (no phantom coupon-date dip)" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      maturity_date: Date.new(2026, 1, 1),
      term_months: 24,
      amount: 1000,
      interest_rate: 12,
      subtype: "fixed_coupon",
      rate_type: "fixed",
      coupon_frequency: "quarterly"
    )

    # Sample monotonically across coupon boundaries; retained-coupon accounting
    # means value is non-decreasing (it would dip at each quarter if coupons
    # were zeroed with no offsetting cash entry).
    dates = (0..24).map { |m| Date.new(2024, 1, 1) >> m }
    values = dates.map { |d| position.estimated_current_value(on: d).to_f }
    values.each_cons(2) do |a, b|
      assert_operator b, :>=, a - 0.01, "value dipped from #{a} to #{b} across a coupon date"
    end
  end

  test "product change re-applies inflation-linked product defaults" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1000,
      product_code: "us_tips_10y",
      first_period_rate: 4.0,
      inflation_margin: 1.0,
      inflation_rate_assumption: 3.0,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.current
    )

    assert position.valid?
    assert_equal "inflation_linked", position.subtype

    position.product_code = "pl_eod"
    assert position.valid?
    assert_equal "inflation_linked", position.subtype
    assert_equal 120, position.term_months
  end

  test "derive_amount_from_units keeps explicit non-par amount for non-inflation positions" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 950,
      subtype: "fixed_coupon",
      term_months: 12,
      interest_rate: 5,
      rate_type: "fixed",
      coupon_frequency: "semi_annual",
      units: 10,
      nominal_per_unit: 100
    )

    assert position.valid?
    assert_equal 950.to_d, position.amount.to_d
    assert_equal 950.to_d, position.send(:cashflow_principal), "a non-inflation-linked bond is valued from the amount paid"
  end

  test "product presets override conflicting rate and coupon settings" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1000,
      product_code: "us_t_note_2y",
      subtype: "other",
      rate_type: "variable",
      coupon_frequency: "at_maturity",
      term_months: 6,
      interest_rate: 4.5
    )

    assert position.valid?
    assert_equal "fixed_coupon", position.subtype
    assert_equal "fixed", position.rate_type
    assert_equal "semi_annual", position.coupon_frequency
    assert_equal 24, position.term_months
  end

  test "current_rate_percent uses the manual inflation-linked rate after the first year" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2014, 5, 31),
      amount: 1000,
      subtype: "rod",
      first_period_rate: 4.0,
      inflation_margin: 0.9,
      inflation_rate_assumption: 1.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2014, 5, 31),
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    current_rate = position.current_rate_percent(on: Date.new(2025, 3, 31))

    assert_in_delta 1.9, current_rate.to_f, 0.001
  end

  test "uses manual assumption for inflation-linked positions after the first year" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2014, 5, 31),
      amount: 1000,
      subtype: "inflation_linked",
      first_period_rate: 4.0,
      inflation_margin: 2.0,
      inflation_rate_assumption: 3.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2014, 5, 31),
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    assert_in_delta 5.0, position.current_rate_percent(on: Date.new(2025, 3, 31)).to_f, 0.001
    assert_equal "manual", position.current_inflation_source(on: Date.new(2025, 3, 31))
  end

  test "values from cached accrual periods match a fresh calculation on every day" do
    positions = [
      @account.bond_positions.build(
        purchased_on: Date.new(2022, 3, 31), amount: 1000, subtype: "inflation_linked",
        first_period_rate: 4.0, inflation_margin: 2.0, inflation_rate_assumption: 3.0, cpi_lag_months: 2,
        units: 10, nominal_per_unit: 100, issue_date: Date.new(2022, 3, 31), term_months: 48,
        rate_type: "variable", coupon_frequency: "monthly"
      ),
      @account.bond_positions.build(
        purchased_on: Date.new(2022, 1, 31), amount: 2000, subtype: "other_bond", term_months: 36,
        interest_rate: 4.25, rate_type: "fixed", coupon_frequency: "semi_annual"
      )
    ]

    positions.each do |position|
      position.valid?
      dates = (position.purchased_on - 3.days..position.maturity_date + 3.days).to_a
      expected = dates.index_with { |date| BondPosition.new(position.attributes).estimated_current_value(on: date) }

      dates.each { |date| assert_equal expected[date], position.estimated_current_value(on: date), "ascending, #{date}" }
      dates.shuffle(random: Random.new(1)).each do |date|
        assert_equal expected[date], position.estimated_current_value(on: date), "shuffled, #{date}"
      end

      later = dates[dates.size / 2]
      position.amount = position.amount + 500
      position.units = position.units + 5 if position.units
      assert_equal BondPosition.new(position.attributes).estimated_current_value(on: later), position.estimated_current_value(on: later)
    end
  end

  test "keeps the manual inflation-linked rate stable within the same annual reset period" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 15),
      amount: 1000,
      subtype: "rod",
      first_period_rate: 4.0,
      inflation_margin: 1.0,
      inflation_rate_assumption: 5.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 1, 15),
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    assert_in_delta 6.0, position.current_rate_percent(on: Date.new(2025, 3, 31)).to_f, 0.001
    assert_in_delta 6.0, position.current_rate_percent(on: Date.new(2025, 9, 30)).to_f, 0.001
  end

  test "hides inflation breakdown during first period" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 5, 31),
      amount: 1000,
      subtype: "rod",
      first_period_rate: 4.0,
      inflation_margin: 0.9,
      inflation_rate_assumption: 1.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 5, 31),
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    assert_nil position.current_inflation_component_percent(on: Date.new(2024, 10, 1))
    assert_nil position.current_inflation_source(on: Date.new(2024, 10, 1))
    assert_nil position.current_margin_percent(on: Date.new(2024, 10, 1))
  end

  test "does not clear requires_rate_review while manual rate periods are unresolved" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "rod",
      term_months: 24,
      first_period_rate: 4.0,
      inflation_margin: 0.9,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 1, 1),
      requires_rate_review: true,
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    position.valid?

    assert position.requires_rate_review?
  end

  test "needs_rate_review ignores stale persisted flags once manual rates are present" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "inflation_linked",
      term_months: 24,
      first_period_rate: 4.0,
      inflation_margin: 0.9,
      inflation_rate_assumption: 3.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 1, 1),
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )
    # Saving clears the flag once rates are complete, so store it directly.
    position.update_column(:requires_rate_review, true)
    assert position.reload.requires_rate_review?

    assert_not_includes BondPosition.needs_rate_review, position
  end

  test "needs_rate_review uses maturity date when a matured position has manual rates" do
    # The first-period rate covers the whole one-year term, and no inflation
    # assumption covers the years after it: the rates resolve through
    # maturity but not through today.
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "inflation_linked",
      term_months: 12,
      maturity_date: Date.new(2025, 1, 1),
      first_period_rate: 4.0,
      inflation_margin: 0.9,
      inflation_rate_assumption: 3.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 1, 1),
      rate_type: "variable",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: false
    )
    position.update_columns(inflation_rate_assumption: nil, requires_rate_review: true)

    travel_to Date.new(2026, 6, 1) do
      assert position.rate_review_complete?(on: position.maturity_date)
      assert_not position.rate_review_complete?(on: Date.current)
      assert_not_includes BondPosition.needs_rate_review, position
    end
  end

  test "needs_rate_review ignores missing first period rate after intro period" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2026, 2, 1),
      amount: 1000,
      subtype: "inflation_linked",
      term_months: 48,
      first_period_rate: nil,
      inflation_margin: 1.0,
      inflation_rate_assumption: 3.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 1, 1),
      rate_type: "variable",
      coupon_frequency: "at_maturity"
    )

    assert_not_includes BondPosition.needs_rate_review, position
  end

  test "auto-settles matured position and withholds standard tax" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: true,
      tax_strategy: "standard",
      tax_rate: 19
    )

    assert position.settle_if_matured!(on: Date.new(2025, 2, 1))

    position.reload
    assert_equal Date.new(2025, 1, 1), position.closed_on
    assert position.tax_withheld.to_d.positive?
    assert position.settlement_amount.to_d.positive?
    settlement_entry = @account.entries.order(created_at: :desc).first
    assert_includes settlement_entry.notes, "Purchase amount:"
    assert_includes settlement_entry.notes, "Total interest:"
    assert_includes settlement_entry.notes, "Tax withheld:"
  end

  test "non-Polish products default to no withholding in a taxable account" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      product_code: "us_t_bill_52w",
      interest_rate: 5,
      auto_close_on_maturity: true
    )

    assert_equal "standard", position.tax_strategy
    assert_equal 0.to_d, position.tax_rate.to_d

    assert position.settle_if_matured!(on: Date.new(2025, 2, 1))

    position.reload
    assert_equal 0.to_d, position.tax_withheld.to_d
    assert_in_delta position.estimated_current_value(on: position.maturity_date).to_f, position.settlement_amount.to_d.to_f, 0.01
  end

  test "Polish products default to Polish withholding tax in a taxable account" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      product_code: "pl_eod"
    )

    position.valid?

    assert_equal "standard", position.tax_strategy
    assert_equal BondPosition::PL_WITHHOLDING_TAX_RATE_PERCENT.to_d, position.tax_rate.to_d
  end

  test "auto-settles position immediately when created already after maturity" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2013, 4, 7),
      amount: 1000,
      subtype: "fixed_coupon",
      term_months: 120,
      issue_date: Date.new(2013, 4, 7),
      interest_rate: 5.0,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: true
    )

    position.save_with_purchase_entry!

    position.reload

    assert position.closed_on.present?
    assert_equal position.maturity_date, position.closed_on
    assert position.settlement_amount.to_d.positive?
  end

  test "auto-settles matured position tax exempt for tax-exempt account wrapper" do
    position = @exempt_account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: true
    )

    # The tax-exempt account wrapper overrides the position's own tax settings.
    assert_equal "standard", position.tax_strategy
    assert_equal "exempt", position.effective_tax_strategy

    assert position.settle_if_matured!(on: Date.new(2025, 2, 1))

    position.reload
    assert_equal 0.to_d, position.tax_withheld.to_d
    assert_in_delta position.estimated_current_value(on: position.maturity_date).to_f, position.settlement_amount.to_d.to_f, 0.01
    settlement_entry = @exempt_account.entries.order(created_at: :desc).first
    assert_includes settlement_entry.notes, "Purchase amount:"
    assert_includes settlement_entry.notes, "Total interest:"
    assert_includes settlement_entry.notes, "Tax withheld: none"
  end

  test "tax-deferred account wrapper also withholds no tax on settlement" do
    ira = @family.accounts.create!(
      accountable: Investment.new(subtype: "ira"),
      name: "Traditional IRA",
      balance: 0,
      currency: "USD"
    )
    position = ira.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      tax_strategy: "standard",
      auto_close_on_maturity: true
    )

    assert_equal "standard", position.tax_strategy
    assert_equal "exempt", position.effective_tax_strategy

    assert position.settle_if_matured!(on: Date.new(2025, 2, 1))
    assert_equal 0.to_d, position.reload.tax_withheld.to_d
  end

  test "a bond keeps its own tax settings for when its account becomes taxable" do
    ira = @family.accounts.create!(
      accountable: Investment.new(subtype: "ira"),
      name: "Traditional IRA",
      balance: 0,
      currency: "USD"
    )
    position = ira.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      tax_strategy: "standard",
      tax_rate: 19,
      auto_close_on_maturity: true
    )
    ira.accountable.update!(subtype: "brokerage")

    assert position.reload.settle_if_matured!(on: Date.new(2025, 2, 1))

    position.reload
    assert_equal "standard", position.tax_strategy
    assert_in_delta 19.0, position.tax_withheld.to_f, 0.01
    settlement = ira.entries.joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
      .where("transactions.extra ->> 'bond_lot_settlement' = 'true'").sole
    assert_equal "standard", settlement.transaction.extra["bond_settlement_tax_strategy"]
  end

  test "auto-buys replacement inflation-linked position and flags rate review" do
    ike = @family.accounts.create!(
      accountable: Investment.new(subtype: "ike", auto_buy_new_bond_issues: true),
      name: "IKE",
      balance: 0,
      currency: "PLN"
    )
    position = create_maturing_inflation_linked_position(ike)

    assert_difference -> { ike.bond_positions.count }, 1 do
      assert position.settle_if_matured!(on: Date.new(2026, 6, 1))
    end

    replacement = ike.bond_positions.where.not(id: position.id).sole

    assert replacement.requires_rate_review?
    assert_equal "inflation_linked", replacement.subtype
    assert_equal "annual", replacement.coupon_frequency
    assert_equal Date.new(2026, 5, 31), replacement.purchased_on
    assert_nil replacement.first_period_rate
    assert_nil replacement.inflation_margin
    assert_equal replacement.units.to_d * 100, replacement.amount.to_d
    assert_operator replacement.amount.to_d, :<=, position.reload.settlement_amount.to_d
    assert replacement.entry.present?
  end

  test "does not auto-buy a replacement unless the account opts in" do
    ike = @family.accounts.create!(
      accountable: Investment.new(subtype: "ike"),
      name: "IKE",
      balance: 0,
      currency: "PLN"
    )
    position = create_maturing_inflation_linked_position(ike)

    assert_no_difference -> { ike.bond_positions.count } do
      assert position.settle_if_matured!(on: Date.new(2026, 6, 1))
    end
  end

  test "auto-settlement for periodic coupon bond retains all coupons in settlement value" do
    position = @exempt_account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "fixed_coupon",
      term_months: 12,
      interest_rate: 12,
      rate_type: "fixed",
      coupon_frequency: "semi_annual",
      auto_close_on_maturity: true
    )

    assert position.settle_if_matured!(on: Date.new(2025, 2, 1))

    position.reload
    # Full year of simple 12% = 120, retained in the settlement value (no coupon
    # is dropped). Tax-exempt wrapper, so no deduction.
    assert_in_delta 1120.0, position.settlement_amount.to_d.to_f, 0.5
  end

  test "applies safe defaults for rate_type and coupon_frequency for inflation-linked positions without preset" do
    position = @account.bond_positions.build(
      purchased_on: Date.current,
      amount: 1000,
      subtype: "inflation_linked",
      term_months: 24,
      first_period_rate: 4.0,
      inflation_margin: 1.0,
      inflation_rate_assumption: 3.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.current,
      rate_type: nil,
      coupon_frequency: nil
    )

    position.valid?
    assert_equal "variable", position.rate_type
    assert_equal "annual", position.coupon_frequency
  end

  test "destroying purchase entry does not remove settled bond positions" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: true,
      tax_strategy: "standard",
      tax_rate: 19
    )
    position.create_purchase_entry!
    position.settle_if_matured!(on: Date.new(2025, 2, 1))

    assert_raises(ActiveRecord::RecordNotDestroyed) do
      position.entry.destroy!
    end

    assert BondPosition.exists?(position.id)
    assert Entry.exists?(position.entry.id)
  end

  test "settle_if_matured! persists requires_rate_review when rates are unresolvable" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "inflation_linked",
      term_months: 12,
      maturity_date: Date.new(2025, 1, 1),
      first_period_rate: nil,
      inflation_margin: 0.9,
      inflation_rate_assumption: nil,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2024, 1, 1),
      auto_close_on_maturity: true,
      rate_type: "variable",
      coupon_frequency: "at_maturity",
      requires_rate_review: true
    )
    # Simulate the flag having been cleared (e.g. a prior review) so we can prove
    # the settlement path re-persists it rather than rolling the write back.
    position.update_column(:requires_rate_review, false)

    # Rates cannot be resolved (no manual assumption, no CPI), so settlement must
    # bail out AND persist the review flag. The write must survive the with_lock
    # transaction rather than being rolled back by a non-local return.
    assert_not position.settle_if_matured!(on: Date.new(2025, 2, 1))

    assert position.reload.requires_rate_review?, "requires_rate_review should persist after an unresolvable settlement"
    assert_nil position.closed_on, "position must remain open when rates are unresolvable"
  end

  test "update_with_purchase_entry! rejects a settled position under the lock" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: true,
      tax_strategy: "standard",
      tax_rate: 19
    )
    position.create_purchase_entry!
    position.settle_if_matured!(on: Date.new(2025, 2, 1))

    # Model-level invariant (defense-in-depth beyond the controller pre-check).
    assert_raises(BondPosition::SettledLotError) do
      position.update_with_purchase_entry!(amount: 9999)
    end
    assert_equal 1000, position.reload.amount
  end

  test "settlement entry cannot be deleted directly after a position settles" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: true,
      tax_strategy: "standard",
      tax_rate: 19
    )
    position.create_purchase_entry!
    position.settle_if_matured!(on: Date.new(2025, 2, 1))

    settlement_entry = @account.entries.find do |e|
      e.entryable.is_a?(Transaction) && e.entryable.extra["bond_lot_settlement"]
    end
    assert_not_nil settlement_entry, "settlement entry should exist after settling"

    # The settlement entry has no bond association (only extra metadata), so
    # the guard must detect it via that metadata, not the association.
    assert_raises(ActiveRecord::RecordNotDestroyed) { settlement_entry.destroy! }
    assert Entry.exists?(settlement_entry.id)
  end

  test "destroying the account cascades through a settled position's purchase entry" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      auto_close_on_maturity: true,
      tax_strategy: "standard",
      tax_rate: 19
    )
    position.create_purchase_entry!
    position.settle_if_matured!(on: Date.new(2025, 2, 1))
    entry_id = position.entry.id

    # The settled guard must NOT block a cascaded destroy (Account/Family
    # deletion); otherwise the account can never be removed once a position settles.
    assert_nothing_raised { @account.destroy! }

    assert_not Account.exists?(@account.id)
    assert_not BondPosition.exists?(position.id)
    assert_not Entry.exists?(entry_id)
  end

  test "auto-buy copies the term into a custom inflation-linked replacement" do
    ike = @family.accounts.create!(
      accountable: Investment.new(subtype: "ike", auto_buy_new_bond_issues: true),
      name: "IKE",
      balance: 0,
      currency: "PLN"
    )
    position = ike.bond_positions.create!(
      purchased_on: Date.new(2020, 1, 1),
      issue_date: Date.new(2020, 1, 1),
      amount: 1000,
      subtype: "inflation_linked",
      term_months: 24,
      first_period_rate: 4.0,
      inflation_margin: 1.0,
      inflation_rate_assumption: 3.0,
      cpi_lag_months: 2,
      units: 10,
      nominal_per_unit: 100
    )
    assert_nil position.product_code

    assert position.settle_if_matured!(on: Date.new(2022, 2, 1))

    replacement = ike.bond_positions.where.not(id: position.id).sole
    assert_equal 24, replacement.term_months
    assert_equal Date.new(2024, 1, 1), replacement.maturity_date
  end

  test "settlement withholds nothing once the account becomes tax-sheltered" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity",
      tax_strategy: "standard",
      tax_rate: 19
    )
    @account.accountable.update!(subtype: "roth_ira")

    assert position.reload.settle_if_matured!(on: Date.new(2025, 2, 1))

    position.reload
    assert_equal 0.to_d, position.tax_withheld.to_d
    assert_equal "standard", position.tax_strategy
    settlement = @account.entries.joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
      .where("transactions.extra ->> 'bond_lot_settlement' = 'true'").sole
    assert_equal 0.to_d, settlement.transaction.extra["bond_settlement_tax_withheld"].to_d
    assert_equal "exempt", settlement.transaction.extra["bond_settlement_tax_strategy"]
  end

  test "destroy_with_purchase_entry! rejects a settled position under the lock" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )
    position.create_purchase_entry!
    assert position.reload.closed_on.present?, "an already matured position settles once its purchase is attached"

    assert_raises(BondPosition::SettledLotError) { position.destroy_with_purchase_entry! }
    assert BondPosition.exists?(position.id)
  end

  test "a settlement that fails after save leaves the saved position and logs the failure" do
    BondPosition.any_instance.stubs(:settle_if_matured!).raises(StandardError, "settlement failed")
    position = @account.bond_positions.build(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 5,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )

    assert_difference -> { DebugLogEntry.where(category: "bond_settlement").count }, 1 do
      assert_nothing_raised { position.save_with_purchase_entry! }
    end
    assert position.reload.open?
    assert position.entry.present?
  end

  test "week-based T-Bill presets mature after an exact number of days" do
    four_week = @account.bond_positions.build(purchased_on: Date.new(2026, 1, 1), amount: 1000, product_code: "us_t_bill_4w", interest_rate: 4)
    fifty_two_week = @account.bond_positions.build(purchased_on: Date.new(2026, 1, 1), amount: 1000, product_code: "us_t_bill_52w", interest_rate: 4)

    assert four_week.valid?
    assert fifty_two_week.valid?
    assert_equal 1, four_week.term_months
    assert_equal Date.new(2026, 1, 29), four_week.maturity_date
    assert_equal Date.new(2026, 12, 31), fifty_two_week.maturity_date
  end

  test "a hidden issue date moves with the purchase date" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2026, 6, 1),
      amount: 1000,
      product_code: "us_t_note_2y",
      interest_rate: 4
    )
    assert_equal Date.new(2026, 6, 1), position.issue_date

    position.update!(purchased_on: Date.new(2026, 5, 1))

    assert_equal Date.new(2026, 5, 1), position.reload.issue_date
    assert_equal Date.new(2028, 5, 1), position.maturity_date
  end

  test "filling in rates clears the review flag on the purchase entry too" do
    ike = @family.accounts.create!(
      accountable: Investment.new(subtype: "ike", auto_buy_new_bond_issues: true),
      name: "IKE",
      balance: 0,
      currency: "PLN"
    )
    create_maturing_inflation_linked_position(ike).settle_if_matured!(on: Date.new(2026, 6, 1))
    replacement = ike.bond_positions.find_by!(requires_rate_review: true)
    assert replacement.entry.transaction.extra["bond_requires_rate_review"]

    replacement.update_with_purchase_entry!(first_period_rate: 5.0, inflation_margin: 1.0)

    extra = replacement.reload.entry.transaction.extra
    assert_not replacement.requires_rate_review?
    assert_nil extra["bond_requires_rate_review"]
    assert extra["bond_auto_purchased"]
  end

  test "labels follow the locale" do
    I18n.with_locale(:pl) do
      assert_equal "Obligacja indeksowana inflacją", BondPosition.long_subtype_label_for("inflation_linked")
      assert_includes BondPosition.product_options_for_select, [ "Bon skarbowy USA (4 tygodnie)", "us_t_bill_4w" ]
    end
  end

  test "bond entries change only through their position" do
    position = @account.bond_positions.build(
      purchased_on: Date.current - 10.days,
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 5,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )
    position.save_with_purchase_entry!
    entry = position.entry

    assert_not entry.update(date: entry.date - 1.day)
    assert entry.errors.of_kind?(:base, :bond_position_managed)
    assert_not entry.reload.update(amount: 5)
    assert_not entry.reload.update(entryable_attributes: { id: entry.entryable_id, kind: "standard" })
    assert entry.reload.update(notes: "Bought at auction")

    extra = entry.entryable.extra
    assert_not entry.update(entryable_attributes: { id: entry.entryable_id, extra: extra.merge("bond_subtype" => "inflation_linked") })
    assert entry.errors.of_kind?(:base, :bond_position_managed)
    assert entry.reload.update(entryable_attributes: { id: entry.entryable_id, extra: extra.merge("provider_note" => "kept") })

    position.update_with_purchase_entry!(amount: 2000)
    assert_equal 2000, entry.reload.amount
  end

  test "save_with_purchase_entry! rechecks the account under its lock" do
    position = @account.bond_positions.build(
      purchased_on: Date.current - 10.days,
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 5,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )
    position.account.stubs(:supports_bond_positions?).returns(false)

    assert_no_difference [ "BondPosition.count", "Entry.count" ] do
      assert_raises(ActiveRecord::RecordInvalid) { position.save_with_purchase_entry! }
    end
    assert_includes position.errors[:base], I18n.t("bond_positions.unsupported_account")
  end

  test "an I bond held ten years is still open" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2014, 1, 1),
      amount: 1000,
      product_code: "us_i_bond",
      first_period_rate: 2.0,
      inflation_margin: 0.1,
      inflation_rate_assumption: 3.0,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.new(2014, 1, 1)
    )
    position.save_with_purchase_entry!

    assert_equal 360, position.term_months
    assert_equal Date.new(2044, 1, 1), position.maturity_date
    assert position.reload.open?
  end

  test "editing a bond keeps a name the user gave its purchase" do
    position = @account.bond_positions.build(
      purchased_on: Date.current - 10.days, amount: 1000, subtype: "fixed_coupon", term_months: 24,
      interest_rate: 4, rate_type: "fixed", coupon_frequency: "semi_annual"
    )
    position.save_with_purchase_entry!

    position.update_with_purchase_entry!(subtype: "zero_coupon")
    assert_equal I18n.t("bond_positions.activity.purchase_name", subtype: BondPosition.long_subtype_label_for("zero_coupon")), position.entry.reload.name

    position.entry.update!(name: "Bill from auction")
    position.update_with_purchase_entry!(interest_rate: 4.5)
    assert_equal "Bill from auction", position.entry.reload.name
  end

  test "leaving an inflation-linked product resets the hidden issue date" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2025, 12, 1), amount: 1000, product_code: "pl_eod",
      first_period_rate: 5.6, inflation_margin: 2.0, inflation_rate_assumption: 3.0,
      units: 10, nominal_per_unit: 100, issue_date: Date.new(2025, 6, 1)
    )
    position.save_with_purchase_entry!

    position.update_with_purchase_entry!(product_code: "us_t_note_2y", interest_rate: 4.0)

    assert_equal Date.new(2025, 12, 1), position.issue_date
    assert_equal Date.new(2027, 12, 1), position.maturity_date
  end

  test "leaving a custom inflation-linked subtype resets the hidden issue date" do
    position = @account.bond_positions.build(
      purchased_on: Date.new(2025, 12, 1), amount: 1000, subtype: "inflation_linked", term_months: 24,
      first_period_rate: 5.0, inflation_margin: 1.5, inflation_rate_assumption: 3.0, cpi_lag_months: 2,
      units: 10, nominal_per_unit: 100, issue_date: Date.new(2025, 6, 1), rate_type: "variable",
      coupon_frequency: "annual"
    )
    position.save_with_purchase_entry!
    assert_equal Date.new(2027, 6, 1), position.maturity_date

    position.update_with_purchase_entry!(
      subtype: "fixed_coupon", interest_rate: 4.0, rate_type: "fixed", coupon_frequency: "semi_annual"
    )

    assert_equal Date.new(2025, 12, 1), position.issue_date
    assert_equal Date.new(2027, 12, 1), position.maturity_date
  end

  test "a tax rate still at the product default follows a product change" do
    position = @account.bond_positions.build(
      purchased_on: Date.current - 10.days, amount: 1000, product_code: "us_tips_10y",
      first_period_rate: 2.0, inflation_margin: 1.0, inflation_rate_assumption: 3.0, units: 10, nominal_per_unit: 100
    )
    position.save_with_purchase_entry!
    assert_equal 0, position.tax_rate.to_d

    position.update_with_purchase_entry!(product_code: "pl_eod", tax_rate: position.tax_rate)
    assert_equal BondPosition::PL_WITHHOLDING_TAX_RATE_PERCENT.to_d, position.reload.tax_rate.to_d

    position.update_with_purchase_entry!(tax_rate: 5)
    position.update_with_purchase_entry!(product_code: "pl_rod", tax_rate: 5)
    assert_equal 5, position.reload.tax_rate.to_d
  end

  test "units left from an inflation-linked product don't change a bill's value" do
    position = @account.bond_positions.build(
      purchased_on: Date.current - 10.days, amount: 1000, product_code: "us_tips_10y",
      first_period_rate: 2.0, inflation_margin: 1.0, inflation_rate_assumption: 3.0, units: 10, nominal_per_unit: 100
    )
    position.save_with_purchase_entry!

    position.update_with_purchase_entry!(product_code: "us_t_bill_52w", amount: 950, interest_rate: 5)

    assert_equal 10, position.units
    assert_equal 950, position.estimated_current_value(on: position.purchased_on)
  end

  test "an ordinary transaction can't be retagged as a bond movement" do
    entry = @account.entries.create!(
      date: Date.current - 3.days,
      name: "Deposit",
      amount: -500,
      currency: "USD",
      entryable: Transaction.new(kind: "standard")
    )

    assert_not entry.update(entryable_attributes: { id: entry.entryable_id, extra: { "bond_lot_id" => SecureRandom.uuid } })
    assert entry.errors.of_kind?(:base, :bond_position_managed)
    assert entry.reload.update(entryable_attributes: { id: entry.entryable_id, extra: { "provider_note" => "kept" } })
  end

  test "an account's currency can't change while it holds bond positions" do
    @account.bond_positions.create!(
      purchased_on: Date.current - 10.days,
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 5,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )

    assert_not @account.update(currency: "EUR")
    assert @account.errors.of_kind?(:currency, :bond_positions_held)
  end

  test "a settlement entry can be deleted once its position is gone" do
    position = @account.bond_positions.create!(
      purchased_on: Date.new(2024, 1, 1),
      amount: 1000,
      subtype: "other_bond",
      term_months: 12,
      interest_rate: 10,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    )
    position.create_purchase_entry!
    settlement = Entry.joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
      .where("transactions.extra ->> 'bond_lot_settlement' = 'true'")
      .find_by!(account: @account)

    BondPosition.where(id: position.id).delete_all

    assert settlement.destroy
  end

  private

    def create_maturing_inflation_linked_position(account)
      position = account.bond_positions.create!(
        purchased_on: Date.new(2014, 5, 31),
        amount: 1000,
        subtype: "rod",
        first_period_rate: 4.0,
        inflation_margin: 0.9,
        inflation_rate_assumption: 4.0,
        cpi_lag_months: 2,
        units: 10,
        nominal_per_unit: 100,
        issue_date: Date.new(2014, 5, 31),
        auto_close_on_maturity: true
      )
      position.update_column(:coupon_frequency, "annual")
      position.reload
    end
end
