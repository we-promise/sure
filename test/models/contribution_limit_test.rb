require "test_helper"

class ContributionLimitTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @member = users(:family_member)
    @tfsa = accounts(:investment)
    @limit = @family.contribution_limits.create!(
      name: "ISA", amount: 20_000, currency: "GBP", year_start_month: 4, year_start_day: 6
    )
  end

  test "tax year containing the start day begins on that day" do
    assert_equal Date.new(2026, 4, 6)..Date.new(2027, 4, 5), @limit.tax_year_range(Date.new(2026, 4, 6))
  end

  test "tax year containing the day before the start day is the previous one" do
    assert_equal Date.new(2025, 4, 6)..Date.new(2026, 4, 5), @limit.tax_year_range(Date.new(2026, 4, 5))
  end

  test "a 1 January start gives the calendar year" do
    @limit.update!(year_start_month: 1, year_start_day: 1)

    assert_equal Date.new(2026, 1, 1)..Date.new(2026, 12, 31), @limit.tax_year_range(Date.new(2026, 12, 31))
    assert_equal Date.new(2027, 1, 1)..Date.new(2027, 12, 31), @limit.tax_year_range(Date.new(2027, 1, 1))
  end

  test "amount may be zero but not negative" do
    @limit.amount = 0
    assert @limit.valid?

    @limit.amount = -0.01
    assert_not @limit.valid?
    assert @limit.errors.of_kind?(:amount, :greater_than_or_equal_to)
  end

  test "year start must be a day every year has" do
    [ [ 2, 29 ], [ 4, 31 ], [ 13, 1 ], [ 0, 1 ], [ 1, 0 ] ].each do |month, day|
      @limit.assign_attributes(year_start_month: month, year_start_day: day)
      assert_not @limit.valid?, "#{month}/#{day} should be invalid"
      assert @limit.errors.of_kind?(:year_start_day, :invalid), "#{month}/#{day} should name the start day"
    end

    @limit.assign_attributes(year_start_month: 2, year_start_day: 28)
    assert @limit.valid?
  end

  test "year start month and day must be in range, not just a valid date" do
    [ [ -1, 1 ], [ 0, 1 ], [ 13, 1 ] ].each do |month, day|
      @limit.assign_attributes(year_start_month: month, year_start_day: day)
      assert_not @limit.valid?, "#{month}/#{day} should be invalid"
      assert @limit.errors.of_kind?(:year_start_month, :inclusion), "#{month}/#{day} should name the start month"
    end

    [ [ 1, -1 ], [ 1, 0 ], [ 1, 32 ] ].each do |month, day|
      @limit.assign_attributes(year_start_month: month, year_start_day: day)
      assert_not @limit.valid?, "#{month}/#{day} should be invalid"
      assert @limit.errors.of_kind?(:year_start_day, :inclusion), "#{month}/#{day} should name the start day"
    end

    [ [ 1, 1 ], [ 12, 31 ] ].each do |month, day|
      @limit.assign_attributes(year_start_month: month, year_start_day: day)
      assert @limit.valid?, "#{month}/#{day} should be valid"
    end
  end

  test "the database refuses a year start no year has" do
    [ [ 4, 31 ], [ 2, 29 ], [ 2, 30 ] ].each do |month, day|
      assert_raises(ActiveRecord::StatementInvalid, "#{month}/#{day} should be refused") do
        ContributionLimit.transaction(requires_new: true) do
          @limit.update_columns(year_start_month: month, year_start_day: day)
        end
      end
    end

    [ [ 4, 30 ], [ 2, 28 ], [ 12, 31 ], [ 1, 31 ] ].each do |month, day|
      @limit.update_columns(year_start_month: month, year_start_day: day)
      assert_equal [ month, day ], @limit.reload.values_at(:year_start_month, :year_start_day)
    end
  end

  test "an investment account of the family can be attached" do
    @limit.accounts << @tfsa

    assert_equal [ @tfsa ], @limit.reload.accounts
  end

  test "another family's account cannot be attached" do
    other = families(:empty).accounts.create!(
      name: "Other TFSA", balance: 0, currency: "USD", accountable: Investment.new
    )

    assert_raises(ActiveRecord::RecordInvalid) { @limit.accounts << other }
    assert_empty @limit.reload.accounts
  end

  test "a new limit naming another family's account is invalid" do
    other = families(:empty).accounts.create!(
      name: "Other TFSA", balance: 0, currency: "USD", accountable: Investment.new
    )
    limit = @family.contribution_limits.new(name: "TFSA", amount: 7000, currency: "CAD", accounts: [ other ])

    assert_not limit.valid?
    assert_no_difference -> { ContributionLimitAccount.count } do
      assert_not limit.save
    end
  end

  test "a depository account cannot be attached" do
    assert_raises(ActiveRecord::RecordInvalid) { @limit.accounts << accounts(:depository) }
    assert_empty @limit.reload.accounts
  end

  test "an account on one limit cannot join a second" do
    @limit.accounts << @tfsa
    second = @family.contribution_limits.create!(name: "RRSP", amount: 1, currency: "CAD")

    assert_raises(ActiveRecord::RecordInvalid) { second.accounts << @tfsa }
    assert_raises(ActiveRecord::RecordNotUnique) do
      ContributionLimitAccount.new(contribution_limit: second, account: @tfsa).save!(validate: false)
    end
  end

  test "deleting an account drops it from the limit" do
    @limit.accounts << @tfsa

    assert_difference -> { ContributionLimitAccount.count }, -1 do
      @tfsa.destroy!
    end
    assert_empty @limit.reload.accounts
  end

  test "visible to a user who can access every account on the limit" do
    @limit.accounts << @tfsa

    assert_includes ContributionLimit.visible_to(@admin), @limit
  end

  test "hidden from a member who cannot access one of its accounts" do
    @limit.accounts << @tfsa
    assert_not AccountShare.exists?(account: @tfsa, user: @member)

    assert_not_includes ContributionLimit.visible_to(@member), @limit

    AccountShare.create!(account: @tfsa, user: @member, permission: "read_only")
    assert_includes ContributionLimit.visible_to(@member), @limit
  end

  test "a limit with no accounts is visible to its family only" do
    assert_includes ContributionLimit.visible_to(@member), @limit
    assert_not_includes ContributionLimit.visible_to(users(:empty)), @limit
  end
end
