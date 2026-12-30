require "test_helper"

class InvestmentStatement::AllocationByTagTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @statement = InvestmentStatement.new(@family)
    @growth = @family.tags.create!(name: "Growth")
    @pension = @family.tags.create!(name: "Pension")
  end

  test "holdings group under the family's tags, largest first" do
    account = investment_account(balance: 1000)
    hold(account, 300, tags: [ @growth ])
    hold(account, 500, tags: [ @pension ])
    hold(account, 200, tags: [ @growth ])

    assert_equal [ [ "Growth", 500, 50.0 ], [ "Pension", 500, 50.0 ] ], figures.sort
    hold(account, 100, tags: [ @pension ])
    assert_equal [ [ @pension.id, "Pension" ], [ @growth.id, "Growth" ] ], segments.map { |s| [ s.id, s.name ] }
  end

  test "an untagged holding and account cash are unclassified" do
    account = investment_account(balance: 1000)
    hold(account, 600, tags: [ @growth ])
    hold(account, 300)

    # 300 untagged and 100 of cash; the cash alone would be 100.
    assert_equal [ [ "Growth", 600, 60.0 ], [ InvestmentStatement::UNCLASSIFIED, 400, 40.0 ] ], figures
  end

  test "a holding with one tag is not split" do
    hold(investment_account(balance: 100), 100, tags: [ @growth ])

    assert_equal [ [ "Growth", 100, 100.0 ] ], figures
  end

  test "a holding with several tags is split equally between them" do
    hold(investment_account(balance: 100), 100, tags: [ @growth, @pension ])

    assert_equal [ [ "Growth", 50, 50.0 ], [ "Pension", 50, 50.0 ] ], figures.sort
  end

  test "the last tag by name takes the remainder, so the parts sum to the holding exactly" do
    income = @family.tags.create!(name: "Income")
    # Tagged out of name order, so insertion order cannot decide the last one.
    hold(investment_account(balance: 200), 200, tags: [ @pension, income, @growth ])

    amounts = segments.to_h { |s| [ s.name, s.amount.amount ] }
    share = BigDecimal("200") / 3

    assert_not_equal 200, share * 3, "precondition: 200 does not divide evenly by 3"
    assert_equal({ "Growth" => share, "Income" => share, "Pension" => 200 - share * 2 }, amounts)
    assert_equal 200, amounts.values.sum
  end

  test "another family's tag on the same security is neither shown nor counted in the split" do
    other_tag = families(:dylan_family).tags.create!(name: "Their scheme")
    holding = hold(investment_account(balance: 100), 100, tags: [ @growth ])
    holding.security.set_tags_for(other_tag.family, [ other_tag.id ])

    assert_equal [ [ "Growth", 100, 100.0 ] ], figures
  end

  test "a security only another family has tagged is unclassified" do
    other_tag = families(:dylan_family).tags.create!(name: "Their scheme")
    holding = hold(investment_account(balance: 100), 100)
    holding.security.set_tags_for(other_tag.family, [ other_tag.id ])

    assert_equal [ [ InvestmentStatement::UNCLASSIFIED, 100, 100.0 ] ], figures
  end

  test "the tag grouping measures the same portfolio as the others" do
    margin = investment_account(balance: 800)
    funded = investment_account(balance: 1500)
    hold(margin, 1000, tags: [ @growth, @pension ])
    hold(funded, 1000)

    assert_equal @statement.allocation_by("sector").sum { |s| s.amount.amount }, segments.sum { |s| s.amount.amount }
    assert_equal 2500, segments.sum { |s| s.amount.amount }
  end

  test "a position in another currency is converted before it is split" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.5)
    hold(investment_account(balance: 100, currency: "EUR"), 100, tags: [ @growth, @pension ])

    assert_equal [ [ "Growth", 75, 50.0 ], [ "Pension", 75, 50.0 ] ], figures.sort
  end

  test "a member sees only the holdings of accounts they can reach" do
    @family.update!(default_account_sharing: "private")
    owner = users(:empty)
    member = @family.users.create!(email: "tag-member@example.com", password: "Password1!", role: "member")
    hold(investment_account(balance: 100, owner: owner), 100, tags: [ @growth ])

    assert_equal [ [ "Growth", 100, 100.0 ] ], figures(InvestmentStatement.new(@family, user: owner))
    assert_empty InvestmentStatement.new(@family, user: member).allocation_by("tag")
  end

  test "more tagged holdings do not add queries" do
    account = investment_account(balance: 1000)
    hold(account, 100, tags: [ @growth ])
    one = capture_sql_queries { fresh_statement.allocation_by("tag") }.size
    3.times { hold(account, 100, tags: [ @growth, @pension ]) }

    assert_equal one, capture_sql_queries { fresh_statement.allocation_by("tag") }.size
  end

  private
    def segments(statement = fresh_statement)
      statement.allocation_by("tag")
    end

    def figures(statement = fresh_statement)
      segments(statement).map { |s| [ s.name, s.amount.amount, s.weight ] }
    end

    def fresh_statement
      InvestmentStatement.new(Family.find(@family.id))
    end

    def investment_account(balance:, currency: "USD", owner: users(:empty))
      @family.accounts.create!(name: "Brokerage #{SecureRandom.hex(3)}", balance: balance, currency: currency,
                               owner: owner, accountable: Investment.new)
    end

    def hold(account, amount, tags: [])
      ticker = "T#{SecureRandom.hex(3).upcase}"
      security = Security.create!(ticker: ticker, name: ticker)
      security.set_tags_for(@family, tags.map(&:id))
      account.holdings.create!(security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: account.currency)
    end
end
