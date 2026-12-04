require "test_helper"

class Zakat::PaymentsTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @account = accounts(:depository)
    @payments = Zakat::Payments.new(user: @user, family: @family)
  end

  test "category finds nothing and creates nothing for a family without one" do
    assert_no_difference "Category.count" do
      assert_nil @payments.category
    end
  end

  test "paid_between is zero without creating the category" do
    assert_no_difference "Category.count" do
      assert_equal Money.new(0, @family.currency), @payments.paid_between(1.year.ago.to_date, Date.current)
    end
  end

  test "record! creates the category once and a positive entry" do
    assert_difference "Category.count", 1 do
      @payments.record!(account: @account, amount: 150, date: Date.current)
      @payments.record!(account: @account, amount: 50, date: Date.current)
    end

    entries = @account.entries.where(name: Zakat::Payments::CATEGORY_NAME).order(:amount)
    assert_equal [ 50, 150 ], entries.map(&:amount)
    assert_equal [ @account.currency ], entries.map(&:currency).uniq
    assert entries.all? { |entry| entry.entryable.category == @payments.category }
  end

  test "record! rejects an account the user does not own" do
    foreign = create_account(owner: users(:family_member))

    assert_no_difference [ "Entry.count", "Category.count" ] do
      assert_raises(ArgumentError) { @payments.record!(account: foreign, amount: 10, date: Date.current) }
    end
  end

  test "record! rejects a zero or negative amount" do
    assert_no_difference "Entry.count" do
      [ 0, -75 ].each do |amount|
        assert_raises(ArgumentError) { @payments.record!(account: @account, amount: amount, date: Date.current) }
      end
    end
  end

  test "paid_between sums only the user's own accounts within the dates" do
    other = Zakat::Payments.new(user: users(:family_member), family: @family)
    foreign = create_account(owner: users(:family_member))

    @payments.record!(account: @account, amount: 100, date: Date.new(2026, 2, 1))
    @payments.record!(account: @account, amount: 40, date: Date.new(2026, 3, 1))
    @payments.record!(account: @account, amount: 999, date: Date.new(2025, 1, 1))
    other.record!(account: foreign, amount: 500, date: Date.new(2026, 2, 1))

    assert_equal Money.new(140, @family.currency), @payments.paid_between(Date.new(2026, 1, 1), Date.new(2026, 3, 1))
  end

  test "paid_between converts each payment on its date" do
    eur = create_account(owner: @user, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: @family.currency, date: Date.new(2026, 2, 1), rate: 1.5)

    @payments.record!(account: eur, amount: 100, date: Date.new(2026, 2, 1))

    assert_equal Money.new(150, @family.currency), @payments.paid_between(Date.new(2026, 1, 1), Date.new(2026, 3, 1))
  end

  test "paid_between ignores other transactions" do
    @payments.find_or_create_category!
    @account.entries.create!(date: Date.current, name: "Groceries", amount: 80, currency: @account.currency, entryable: Transaction.new)

    assert_equal Money.new(0, @family.currency), @payments.paid_between(1.week.ago.to_date, Date.current)
  end

  private
    def create_account(owner:, currency: "USD")
      Account.create!(
        family: @family, owner: owner, name: "Account #{SecureRandom.hex(3)}", balance: 1000, currency: currency,
        accountable: Depository.new(subtype: "checking")
      )
    end
end
