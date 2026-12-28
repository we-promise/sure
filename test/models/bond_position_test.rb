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
  end

  test "maturity follows the purchase date and term" do
    position = build_position(purchased_on: Date.new(2026, 1, 15), term_months: 24)
    assert position.valid?
    assert_equal Date.new(2028, 1, 15), position.maturity_date

    position.purchased_on = Date.new(2026, 3, 1)
    position.valid?
    assert_equal Date.new(2028, 3, 1), position.maturity_date
  end

  test "requires a positive amount and term and a non-negative rate" do
    position = build_position(amount: 0, term_months: 0, interest_rate: -1)

    assert_not position.valid?
    assert position.errors.of_kind?(:amount, :greater_than)
    assert position.errors.of_kind?(:term_months, :greater_than)
    assert position.errors.of_kind?(:interest_rate, :greater_than_or_equal_to)

    position = build_position(interest_rate: nil)
    assert_not position.valid?
    assert position.errors.of_kind?(:interest_rate, :not_a_number)
  end

  test "accepts only fixed-rate subtypes, known products and frequencies" do
    assert_not build_position(subtype: "inflation_linked").valid?
    assert_not build_position(product_code: "pl_edo").valid?
    assert_not build_position(coupon_frequency: "weekly").valid?
  end

  test "a product fixes the subtype, term and coupon frequency" do
    position = build_position(product_code: "us_t_note_10y", subtype: "zero_coupon", term_months: 3, coupon_frequency: "annual")
    position.valid?

    assert_equal "fixed_coupon", position.subtype
    assert_equal 120, position.term_months
    assert_equal "semi_annual", position.coupon_frequency
    assert_equal position.purchased_on + 10.years, position.maturity_date
  end

  test "week-based bills mature after an exact number of days" do
    four_week = build_position(product_code: "us_t_bill_4w", purchased_on: Date.new(2026, 1, 1))
    year_bill = build_position(product_code: "us_t_bill_52w", purchased_on: Date.new(2026, 1, 1))
    [ four_week, year_bill ].each(&:valid?)

    assert_equal Date.new(2026, 1, 29), four_week.maturity_date
    assert_equal Date.new(2026, 12, 31), year_bill.maturity_date
  end

  test "a zero-coupon bond pays at maturity" do
    position = build_position(subtype: "zero_coupon", coupon_frequency: "quarterly")
    position.valid?

    assert_equal "at_maturity", position.coupon_frequency
  end

  test "save_with_purchase_entry! books the purchase in the account's currency" do
    position = build_position(amount: 1000, purchased_on: Date.new(2026, 1, 10))
    position.save_with_purchase_entry!

    entry = position.entry
    assert entry.persisted?
    assert_equal Date.new(2026, 1, 10), entry.date
    assert_equal 1000, entry.amount
    assert_equal "USD", entry.currency
    assert_equal "funds_movement", entry.transaction.kind
    assert_equal({ "bond_position_id" => position.id }, entry.transaction.extra)
    assert_equal "Bond purchase: Fixed Coupon Bond", entry.name
    assert entry.transaction.bond_position_movement?
    assert_equal position, entry.transaction.bond_position
  end

  test "save_with_purchase_entry! rechecks the account under its lock" do
    position = build_position
    @account.stubs(:supports_bond_positions?).returns(false)

    assert_no_difference [ "BondPosition.count", "Entry.count" ] do
      assert_raises(ActiveRecord::RecordInvalid) { position.save_with_purchase_entry! }
    end
    assert position.errors.of_kind?(:base, :unsupported_account)
  end

  test "an invalid position books no purchase" do
    position = build_position(amount: -5)

    assert_no_difference [ "BondPosition.count", "Entry.count" ] do
      assert_raises(ActiveRecord::RecordInvalid) { position.save_with_purchase_entry! }
    end
  end

  test "update_with_purchase_entry! moves the purchase with the bond" do
    position = create_position(amount: 1000, purchased_on: Date.new(2026, 1, 10))

    position.update_with_purchase_entry!(amount: 1500, purchased_on: Date.new(2026, 2, 1), subtype: "zero_coupon")

    entry = position.entry.reload
    assert_equal 1500, entry.amount
    assert_equal Date.new(2026, 2, 1), entry.date
    assert_equal "Bond purchase: Zero-Coupon Bill", entry.name
  end

  test "a bond with a product is named after the product" do
    position = create_position(product_code: "us_t_note_2y")

    assert_equal "US T-Note (2 years)", position.display_name
    assert_equal "Bond purchase: US T-Note (2 years)", position.entry.name
  end

  test "changing the product renames a generated purchase name" do
    position = create_position(product_code: "us_t_note_2y")

    position.update_with_purchase_entry!(product_code: "us_t_bill_52w")
    assert_equal "Bond purchase: US T-Bill (52 weeks)", position.entry.reload.name

    position.update_with_purchase_entry!(product_code: "", subtype: "fixed_coupon", term_months: 24)
    assert_equal "Bond purchase: Fixed Coupon Bond", position.entry.reload.name
  end

  test "a purchase named after the bond's type follows its product on edit" do
    position = create_position(product_code: "us_t_note_2y")
    position.entry.update_columns(name: "Bond purchase: Fixed Coupon Bond")

    position.update_with_purchase_entry!(amount: 1200)

    assert_equal "Bond purchase: US T-Note (2 years)", position.entry.reload.name
  end

  test "editing a bond keeps a name the user gave its purchase" do
    position = create_position
    position.entry.update!(name: "Treasury auction")

    position.update_with_purchase_entry!(subtype: "zero_coupon")

    assert_equal "Treasury auction", position.entry.reload.name
  end

  test "deleting the purchase entry deletes the bond" do
    position = create_position

    assert_difference "BondPosition.count", -1 do
      position.entry.destroy!
    end
  end

  test "destroy_with_purchase_entry! removes the bond and its purchase" do
    position = create_position
    entry_id = position.entry_id

    position.destroy_with_purchase_entry!

    assert_not BondPosition.exists?(position.id)
    assert_not Entry.exists?(entry_id)
  end

  test "deleting the account deletes its bonds" do
    position = create_position

    @account.destroy!

    assert_not BondPosition.exists?(position.id)
  end

  test "a purchase entry changes only through its bond" do
    entry = create_position(amount: 1000).entry

    assert_not entry.update(amount: 2000)
    assert entry.errors.of_kind?(:base, :bond_position_managed)
    assert_not entry.reload.update(date: entry.date - 1.day)
    assert_not entry.reload.update(excluded: true)
    assert entry.reload.update(notes: "Bought at auction")
  end

  test "an ordinary transaction can't be retagged as a bond purchase" do
    entry = @account.entries.create!(
      name: "Deposit", date: Date.current, amount: -100, currency: "USD",
      entryable: Transaction.new(extra: { "source" => "manual" })
    )

    entry.entryable.extra = entry.entryable.extra.merge("bond_position_id" => SecureRandom.uuid)
    assert_not entry.save
    assert entry.errors.of_kind?(:base, :bond_position_managed)
  end

  test "a purchase entry has no editable category" do
    assert_not create_position.entry.transaction.category_editable?
  end

  test "an account's currency can't change while it holds bonds" do
    create_position

    assert_not @account.update(currency: "EUR")
    assert @account.errors.of_kind?(:currency, :bond_positions_held)
  end

  test "a bond paying at maturity compounds once a year" do
    position = build_position(purchased_on: Date.new(2026, 1, 1), term_months: 24, interest_rate: 10, coupon_frequency: "at_maturity")
    position.valid?

    assert_in_delta 1000 * 0.10 * 181 / 365 + 1000, position.estimated_current_value(on: Date.new(2026, 7, 1)).to_f, 0.0001
    assert_equal BigDecimal("1100"), position.estimated_current_value(on: Date.new(2027, 1, 1))
    assert_equal BigDecimal("1210"), position.estimated_current_value(on: Date.new(2028, 1, 1))
  end

  test "a coupon bond keeps its coupons in its value" do
    position = build_position(purchased_on: Date.new(2024, 1, 1), term_months: 24, interest_rate: 12, coupon_frequency: "semi_annual")
    position.valid?

    assert_equal BigDecimal("1120"), position.estimated_current_value(on: Date.new(2025, 1, 1)).round(6)
    assert_equal BigDecimal("1240"), position.estimated_current_value(on: Date.new(2026, 1, 1)).round(6)
  end

  test "a coupon bond's value never drops across a coupon date" do
    position = build_position(purchased_on: Date.new(2024, 1, 1), term_months: 24, interest_rate: 12, coupon_frequency: "quarterly")
    position.valid?

    values = (0..24).map { |month| position.estimated_current_value(on: Date.new(2024, 1, 1) >> month) }
    values.each_cons(2) { |earlier, later| assert_operator later, :>=, earlier }
  end

  test "nothing accrues before purchase or after maturity" do
    position = build_position(purchased_on: Date.new(2026, 1, 1), term_months: 6, interest_rate: 12, coupon_frequency: "at_maturity")
    position.valid?

    assert_equal BigDecimal("1000"), position.estimated_current_value(on: Date.new(2025, 12, 1))
    assert_equal position.estimated_current_value(on: position.maturity_date),
                 position.estimated_current_value(on: position.maturity_date + 1.year)
  end

  test "a full bond year earns the full rate whether it has 365 or 366 days" do
    leap_year = build_position(purchased_on: Date.new(2023, 3, 1), term_months: 24, interest_rate: 10, coupon_frequency: "at_maturity")
    plain_year = build_position(purchased_on: Date.new(2024, 3, 1), term_months: 24, interest_rate: 10, coupon_frequency: "at_maturity")
    [ leap_year, plain_year ].each(&:valid?)

    assert_equal BigDecimal("1100"), leap_year.estimated_current_value(on: Date.new(2024, 3, 1))
    assert_equal BigDecimal("1100"), plain_year.estimated_current_value(on: Date.new(2025, 3, 1))
  end

  test "a bond bought on 29 February has its anniversary on 28 February" do
    position = build_position(purchased_on: Date.new(2024, 2, 29), term_months: 48, interest_rate: 10, coupon_frequency: "at_maturity")
    position.valid?

    assert_equal Date.new(2028, 2, 29), position.maturity_date
    assert_equal BigDecimal("1100"), position.estimated_current_value(on: Date.new(2025, 2, 28))
    assert_operator position.estimated_current_value(on: Date.new(2025, 2, 27)), :<, BigDecimal("1100")
    assert_equal [ Date.new(2025, 2, 28), Date.new(2026, 2, 28), Date.new(2027, 2, 28), Date.new(2028, 2, 29) ],
                 position.accrual_history(on: Date.new(2030, 1, 1)).map(&:end_on)
  end

  test "values resumed from earlier periods match a fresh calculation on every day" do
    positions = [
      build_position(purchased_on: Date.new(2022, 1, 31), amount: 2000, term_months: 36, interest_rate: 4.25, coupon_frequency: "semi_annual"),
      build_position(purchased_on: Date.new(2022, 3, 31), amount: 1000, term_months: 48, interest_rate: 6, coupon_frequency: "at_maturity"),
      build_position(purchased_on: Date.new(2023, 5, 31), amount: 500, term_months: 14, interest_rate: 5, coupon_frequency: "monthly")
    ]

    positions.each do |position|
      position.valid?
      dates = (position.purchased_on - 3.days..position.maturity_date + 3.days).to_a
      expected = dates.index_with { |date| BondPosition.new(position.attributes).estimated_current_value(on: date) }

      dates.each { |date| assert_equal expected[date], position.estimated_current_value(on: date), "ascending, #{date}" }
      dates.shuffle(random: Random.new(1)).each { |date| assert_equal expected[date], position.estimated_current_value(on: date), "shuffled, #{date}" }

      later = dates[dates.size / 2]
      position.amount += 500
      assert_equal BondPosition.new(position.attributes).estimated_current_value(on: later), position.estimated_current_value(on: later)
    end
  end

  test "the history lists full periods and one cut short by today" do
    position = build_position(purchased_on: Date.new(2024, 1, 1), term_months: 120, interest_rate: 4, coupon_frequency: "semi_annual")
    position.valid?

    history = position.accrual_history(on: Date.new(2025, 3, 1))

    assert_equal [ 1, 2, 3 ], history.map(&:number)
    assert_equal [ false, false, true ], history.map(&:partial?)
    assert_equal Date.new(2025, 3, 1), history.last.end_on
    assert_equal position.estimated_current_value(on: Date.new(2025, 3, 1)), history.last.closing_value
    history.each { |period| assert_equal period.opening_value + period.interest, period.closing_value }
  end

  test "the history of a bond paying at maturity capitalizes each full year" do
    position = build_position(purchased_on: Date.new(2024, 1, 1), term_months: 24, interest_rate: 10, coupon_frequency: "at_maturity")
    position.valid?

    history = position.accrual_history(on: Date.new(2027, 1, 1))

    assert_equal [ BigDecimal("1000"), BigDecimal("1100") ], history.map(&:opening_value)
    assert_equal [ BigDecimal("100"), BigDecimal("110") ], history.map(&:interest)
    assert history.none?(&:partial?)
  end

  test "every full coupon period earns the rate divided by the coupons a year" do
    position = build_position(purchased_on: Date.new(2024, 1, 1), term_months: 24, interest_rate: 4, coupon_frequency: "semi_annual")
    position.valid?

    history = position.accrual_history(on: Date.new(2026, 1, 1))

    assert_equal [ 182, 184, 181, 184 ], history.map { |period| (period.end_on - period.start_on).to_i }
    assert_equal [ BigDecimal("20") ] * 4, history.map(&:interest)
  end

  test "a period cut short earns its share of the period by days" do
    position = build_position(purchased_on: Date.new(2024, 1, 1), term_months: 24, interest_rate: 4, coupon_frequency: "semi_annual")
    position.valid?

    assert_equal BigDecimal("1000") + BigDecimal("20") * 91 / 182, position.estimated_current_value(on: Date.new(2024, 4, 1))
  end

  test "a bond saved after its maturity settles into cash at once" do
    position = create_position(purchased_on: Date.new(2024, 1, 1), term_months: 12, interest_rate: 4, coupon_frequency: "semi_annual")

    assert position.settled?
    assert_equal Date.new(2025, 1, 1), position.closed_on

    settlement = position.settlement_entry
    assert_equal Date.new(2025, 1, 1), settlement.date
    assert_equal BigDecimal("-1040"), settlement.amount
    assert_equal "USD", settlement.currency
    assert_equal "Bond matured: Fixed Coupon Bond", settlement.name
    assert_equal "funds_movement", settlement.transaction.kind
    assert_equal({ "bond_position_id" => position.id, "bond_settlement" => true }, settlement.transaction.extra)
    assert_equal position, settlement.transaction.bond_position

    assert position.held_on?(Date.new(2024, 12, 31))
    assert_not position.held_on?(Date.new(2025, 1, 1))
  end

  test "settle_if_matured! waits for the maturity date and settles once" do
    position = travel_to(Date.new(2026, 1, 1)) { create_position(purchased_on: Date.new(2026, 1, 1), term_months: 6) }

    assert_not position.settle_if_matured!(on: Date.new(2026, 6, 30))
    assert_not position.settled?

    assert_difference "Entry.count", 1 do
      assert position.settle_if_matured!(on: Date.new(2026, 7, 3))
      assert_not position.settle_if_matured!(on: Date.new(2026, 7, 4))
    end
    assert_equal Date.new(2026, 7, 1), position.reload.closed_on
  end

  test "a bond corrected to a maturity already past settles" do
    position = create_position(purchased_on: Date.new(2026, 1, 1), term_months: 24)

    position.update_with_purchase_entry!(purchased_on: Date.new(2024, 1, 1))

    assert position.reload.settled?
    assert_equal Date.new(2026, 1, 1), position.settlement_entry.date
  end

  test "a settled bond can't be changed" do
    position = create_position(purchased_on: Date.new(2024, 1, 1), term_months: 12)

    error = assert_raises(ActiveRecord::RecordInvalid) { position.update_with_purchase_entry!(amount: 5000) }
    assert error.record.errors.of_kind?(:base, :settled)
    assert_equal BigDecimal("1000"), position.reload.amount
  end

  test "a settlement entry changes only through its bond" do
    settlement = create_position(purchased_on: Date.new(2024, 1, 1), term_months: 12).settlement_entry

    assert_not settlement.update(amount: -5)
    assert settlement.errors.of_kind?(:base, :bond_position_managed)
  end

  test "deleting a settled bond removes its purchase and settlement" do
    position = create_position(purchased_on: Date.new(2024, 1, 1), term_months: 12)
    entry_ids = [ position.entry_id, position.settlement_entry_id ]

    position.destroy_with_purchase_entry!

    assert_not BondPosition.exists?(position.id)
    assert_empty Entry.where(id: entry_ids)
  end

  test "deleting a settlement entry deletes its bond and purchase" do
    position = create_position(purchased_on: Date.new(2024, 1, 1), term_months: 12)
    purchase_id = position.entry_id

    position.settlement_entry.destroy!

    assert_not BondPosition.exists?(position.id)
    assert_not Entry.exists?(purchase_id)
  end

  private
    def build_position(**attributes)
      @account.bond_positions.build({
        purchased_on: Date.new(2026, 1, 1),
        amount: 1000,
        subtype: "fixed_coupon",
        interest_rate: 4.25,
        term_months: 24,
        coupon_frequency: "semi_annual"
      }.merge(attributes))
    end

    def create_position(**attributes)
      build_position(**attributes).tap(&:save_with_purchase_entry!)
    end
end
