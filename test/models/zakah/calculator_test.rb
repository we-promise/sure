require "test_helper"
require "ostruct"

class Zakah::CalculatorTest < ActiveSupport::TestCase
  setup do
    @islamweb = Zakah::Madhabs::Islamweb.new
    @gap = Zakah::Gap.new(reason: :missing_fx_rate)
    @other_gap = Zakah::Gap.new(reason: :missing_metal_quote, subject: :gold)
  end

  test "surplus_first: no debt deducts nothing" do
    net = Zakah::Calculator.net(breakdown(total: 20_000, debt: 0, surplus: 10_000), rules: @islamweb)

    assert_equal usd(0), net.deductible.amount
    assert_equal usd(0), net.surplus_applied.amount
    assert_equal usd(20_000), net.net.amount
  end

  test "surplus_first: surplus covers the whole debt" do
    net = Zakah::Calculator.net(breakdown(total: 20_000, debt: 8_000, surplus: 10_000), rules: @islamweb)

    assert_equal usd(0), net.deductible.amount
    assert_equal usd(8_000), net.surplus_applied.amount
    assert_equal usd(20_000), net.net.amount
  end

  test "surplus_first: surplus covers part of the debt" do
    net = Zakah::Calculator.net(breakdown(total: 20_000, debt: 15_000, surplus: 10_000), rules: @islamweb)

    assert_equal usd(5_000), net.deductible.amount
    assert_equal usd(10_000), net.surplus_applied.amount
    assert_equal usd(15_000), net.net.amount
  end

  test "debt above the zakatable total leaves a Money zero" do
    net = Zakah::Calculator.net(breakdown(total: 1_000, debt: 15_000, surplus: 0), rules: @islamweb)

    assert_kind_of Money, net.net.amount
    assert_equal usd(0), net.net.amount
  end

  test "full deducts the whole debt" do
    net = Zakah::Calculator.net(breakdown(total: 20_000, debt: 15_000, surplus: 10_000), rules: rules(:full))

    assert_equal usd(15_000), net.deductible.amount
    assert_equal usd(0), net.surplus_applied.amount
    assert_equal usd(5_000), net.net.amount
  end

  test "none deducts nothing" do
    net = Zakah::Calculator.net(breakdown(total: 20_000, debt: 15_000, surplus: 10_000), rules: rules(:none))

    assert_equal usd(0), net.deductible.amount
    assert_equal usd(0), net.surplus_applied.amount
    assert_equal usd(20_000), net.net.amount
  end

  test "an unknown debt method raises" do
    assert_raises(ArgumentError) { Zakah::Calculator.net(breakdown(total: 1), rules: rules(:bogus)) }
  end

  test "mixed currencies raise even where Money only reports" do
    Money.stubs(:strict_currency?).returns(false)
    mixed = breakdown(total: 100, debt: 0, surplus: 0).with(eligible_debt: Money.new(10, "EUR"))

    assert_raises(Money::CurrencyMismatchError) { Zakah::Calculator.net(mixed, rules: @islamweb) }
  end

  test "a foreign-currency amount anywhere in the breakdown raises" do
    Money.stubs(:strict_currency?).returns(false)
    stray = breakdown(total: 100, debt: 10, surplus: 0).with(earned_interest: Money.new(5, "EUR"))

    assert_raises(Money::CurrencyMismatchError) { Zakah::Calculator.net(stray, rules: @islamweb) }
  end

  test "a gap does not hide a currency mismatch" do
    Money.stubs(:strict_currency?).returns(false)
    mixed = breakdown(total: 100, debt: 0, surplus: nil, gaps: [ @gap ]).with(eligible_debt: Money.new(10, "EUR"))

    assert_raises(Money::CurrencyMismatchError) { Zakah::Calculator.net(mixed, rules: @islamweb) }
  end

  test "comparing checks currencies before reporting incomplete" do
    Money.stubs(:strict_currency?).returns(false)
    net = Zakah::Figure.known(usd(100))

    assert_raises(Money::CurrencyMismatchError) do
      Zakah::Calculator.compare(net: net, nisab: nisab_value(Money.new(100, "EUR"), gaps: [ @gap ]))
    end
  end

  test "breakdown gaps make both figures incomplete" do
    net = Zakah::Calculator.net(breakdown(total: 20_000, debt: 0, surplus: 0, gaps: [ @gap ]), rules: @islamweb)

    assert_nil net.deductible.amount
    assert_nil net.net.amount
    assert_equal [ @gap ], net.deductible.gaps
    assert_equal [ @gap ], net.net.gaps
    assert_equal [ @gap ], net.surplus_applied.gaps
  end

  test "a missing amount without a reason is incomplete, not an error" do
    net = Zakah::Calculator.net(breakdown(total: 20_000, debt: nil, surplus: 0), rules: @islamweb)

    expected = [ Zakah::Gap.new(reason: :missing_amount, subject: :eligible_debt) ]
    assert_nil net.deductible.amount
    assert_nil net.net.amount
    assert_equal expected, net.deductible.gaps
    assert_equal expected, net.net.gaps
  end

  test "required fields per method" do
    assert_equal %i[zakatable_total eligible_debt surplus_assets], Zakah::Calculator.required_fields(:surplus_first)
    assert_equal %i[zakatable_total eligible_debt], Zakah::Calculator.required_fields(:full)
    assert_equal %i[zakatable_total], Zakah::Calculator.required_fields(:none)
    assert_equal %i[zakatable_total eligible_debt], Zakah::Calculator.required_fields(:surplus_first, eligible_debt: usd(0))
    assert_equal %i[zakatable_total eligible_debt surplus_assets], Zakah::Calculator.required_fields(:surplus_first, eligible_debt: usd(1))
    assert_raises(ArgumentError) { Zakah::Calculator.required_fields(:bogus) }
  end

  test "with no debt the surplus isn't read" do
    net = Zakah::Calculator.net(breakdown(total: 20_000, debt: 0, surplus: nil), rules: @islamweb)

    assert_equal usd(0), net.deductible.amount
    assert_equal usd(0), net.surplus_applied.amount
    assert_equal usd(20_000), net.net.amount
    assert_empty net.deductible.gaps + net.surplus_applied.gaps + net.net.gaps
  end

  test "each figure takes only its own reasons" do
    review = Zakah::Gap.new(reason: :needs_review)
    unknown_total = breakdown(total: nil, debt: 1_000, surplus: 400, gaps: [ review ])
      .with(amount_gaps: { zakatable_total: [ review ], eligible_debt: [], surplus_assets: [] })

    net = Zakah::Calculator.net(unknown_total, rules: @islamweb)

    assert_equal usd(600), net.deductible.amount
    assert_equal usd(400), net.surplus_applied.amount
    assert_nil net.net.amount
    assert_equal [ review ], net.net.gaps

    unknown_debt = breakdown(total: 20_000, debt: nil, surplus: 400, gaps: [ @gap ])
      .with(amount_gaps: { zakatable_total: [], eligible_debt: [ @gap ], surplus_assets: [] })

    net = Zakah::Calculator.net(unknown_debt, rules: @islamweb)

    assert_equal [ @gap ], net.deductible.gaps
    assert_equal [ @gap ], net.surplus_applied.gaps
    assert_equal [ @gap ], net.net.gaps
  end

  test "with no amount known nothing is known" do
    nothing = breakdown(total: nil, debt: nil, surplus: nil).with(earned_interest: nil, interest_owed: nil)

    net = Zakah::Calculator.net(nothing, rules: rules(:none))

    expected = [ Zakah::Gap.new(reason: :missing_amount, subject: :zakatable_total) ]
    assert_equal expected, net.deductible.gaps
    assert_equal expected, net.net.gaps
  end

  test "exactly at nisab counts as reaching it" do
    comparison = Zakah::Calculator.compare(net: Zakah::Figure.known(usd(5_950)), nisab: nisab_value(usd(5_950)))

    assert_equal :at_or_above_nisab, comparison.status
    assert_empty comparison.gaps
  end

  test "one cent below nisab is below" do
    comparison = Zakah::Calculator.compare(net: Zakah::Figure.known(usd(BigDecimal("5949.99"))), nisab: nisab_value(usd(5_950)))

    assert_equal :below_nisab, comparison.status
  end

  test "any gap makes the comparison incomplete, with the reasons from both sides" do
    incomplete_net = Zakah::Figure.incomplete([ @gap ])
    complete_net = Zakah::Figure.known(usd(100))
    incomplete_nisab = nisab_value(nil, gaps: [ @other_gap ])

    both = Zakah::Calculator.compare(net: incomplete_net, nisab: incomplete_nisab)
    assert_equal :incomplete, both.status
    assert_equal [ @gap, @other_gap ], both.gaps

    assert_equal [ @other_gap ], Zakah::Calculator.compare(net: complete_net, nisab: incomplete_nisab).gaps
    assert_equal [ @gap ], Zakah::Calculator.compare(net: incomplete_net, nisab: nisab_value(usd(5_950))).gaps
  end

  test "a nisab without a threshold or a reason is incomplete" do
    comparison = Zakah::Calculator.compare(net: Zakah::Figure.known(usd(100)), nisab: nisab_value(nil))

    assert_equal :incomplete, comparison.status
    assert_equal [ Zakah::Gap.new(reason: :missing_amount, subject: :nisab_threshold) ], comparison.gaps
  end

  test "comparing mixed currencies raises" do
    Money.stubs(:strict_currency?).returns(false)

    assert_raises(Money::CurrencyMismatchError) do
      Zakah::Calculator.compare(net: Zakah::Figure.known(usd(100)), nisab: nisab_value(Money.new(100, "EUR")))
    end
    assert_raises(Money::CurrencyMismatchError) do
      Zakah::Calculator.compare(net: Zakah::Figure.known(usd(100)),
                                nisab: nisab_value(usd(100)).with(gold: Money.new(1, "EUR")))
    end
  end

  test "with no accounts chosen and missing prices the estimate is incomplete, never below nisab" do
    user = users(:family_admin)
    day = Date.current - 30
    net = Zakah::Calculator.net(Zakah::NetWealth.new(user).on(day), rules: @islamweb)

    comparison = Zakah::Calculator.compare(net: net.net, nisab: Zakah::Nisab.new(user).on(day))

    assert_equal :incomplete, comparison.status
    assert_equal [ Zakah::NetWealth::NO_ACCOUNTS_CHOSEN ] + missing_quotes(day), comparison.gaps
  end

  test "exactly at nisab with a complete hawl is due at 2.5%" do
    result = result_for(net: 5_950, nisab: 5_950)

    assert_equal :due, result.status
    assert_equal usd(BigDecimal("148.75")), result.due
    assert_equal Date.new(2026, 3, 1), result.anniversary_on
    assert_empty result.gaps
  end

  test "the amount due rounds to the cent" do
    result = result_for(net: BigDecimal("5949.99"), nisab: 5_000)

    assert_equal usd(BigDecimal("148.75")), result.due
  end

  test "the rate applies to the whole net, not the part above nisab" do
    assert_equal usd(500), result_for(net: 20_000, nisab: 5_950).due
  end

  test "below nisab with a complete hawl owes nothing" do
    result = result_for(net: 100, nisab: 5_950)

    assert_equal :below_nisab, result.status
    assert_nil result.due
    assert_empty result.gaps
  end

  test "a hawl not yet complete is pending, even above nisab" do
    anniversary = Date.new(2027, 2, 1)
    result = result_for(net: 20_000, nisab: 5_950, hawl: hawl_status(complete: false, anniversary_on: anniversary))

    assert_equal :hawl_pending, result.status
    assert_nil result.due
    assert_equal anniversary, result.anniversary_on
    assert_empty result.gaps
  end

  test "hawl gaps make the result incomplete with the reasons from both" do
    hawl = hawl_status(complete: true, anniversary_on: nil, gaps: [ @gap ])
    complete = Zakah::Calculator::Comparison.new(status: :at_or_above_nisab, gaps: [])
    incomplete = Zakah::Calculator::Comparison.new(status: :incomplete, gaps: [ @gap, @other_gap ])

    result = Zakah::Calculator.result(hawl: hawl, comparison: complete, net: Zakah::Figure.known(usd(20_000)), rules: @islamweb)
    assert_equal :incomplete, result.status
    assert_nil result.due
    assert_equal [ @gap ], result.gaps

    merged = Zakah::Calculator.result(hawl: hawl, comparison: incomplete, net: Zakah::Figure.incomplete([ @gap ]), rules: @islamweb)
    assert_equal [ @gap, @other_gap ], merged.gaps
  end

  test "an incomplete comparison with a complete hawl is incomplete" do
    comparison = Zakah::Calculator::Comparison.new(status: :incomplete, gaps: [ @other_gap ])
    result = Zakah::Calculator.result(hawl: hawl_status(complete: true, anniversary_on: Date.new(2026, 3, 1)),
                                      comparison: comparison, net: Zakah::Figure.known(usd(100)), rules: @islamweb)

    assert_equal :incomplete, result.status
    assert_nil result.due
    assert_equal [ @other_gap ], result.gaps
  end

  test "a hawl without an anniversary or a reason is incomplete, pending or complete" do
    [ false, true ].each do |complete|
      result = result_for(net: 20_000, nisab: 5_950, hawl: hawl_status(complete: complete, anniversary_on: nil))

      assert_equal :incomplete, result.status
      assert_nil result.due
      assert_equal [ Zakah::Gap.new(reason: :missing_anniversary) ], result.gaps
    end
  end

  test "a missing anniversary preserves comparison gaps" do
    hawl = hawl_status(complete: true, anniversary_on: nil)
    net = Zakah::Figure.known(usd(100))
    comparison = Zakah::Calculator.compare(net: net, nisab: nisab_value(nil))

    result = Zakah::Calculator.result(hawl: hawl, comparison: comparison, net: net, rules: @islamweb)

    assert_equal :incomplete, result.status
    assert_equal [ Zakah::Gap.new(reason: :missing_anniversary), Zakah::Gap.new(reason: :missing_amount, subject: :nisab_threshold) ], result.gaps
  end

  test "no hawl date, no accounts chosen and missing prices give an incomplete result" do
    user = users(:family_admin)
    day = Date.current - 30
    net = Zakah::Calculator.net(Zakah::NetWealth.new(user).on(day), rules: @islamweb)
    comparison = Zakah::Calculator.compare(net: net.net, nisab: Zakah::Nisab.new(user).on(day))

    result = Zakah::Calculator.result(hawl: Zakah::Hawl.new(user).status(day), comparison: comparison,
                                      net: net.net, rules: @islamweb)

    assert_equal :incomplete, result.status
    assert_nil result.due
    assert_equal [ Zakah::Gap::NOT_BUILT, Zakah::NetWealth::NO_ACCOUNTS_CHOSEN ] + missing_quotes(day), result.gaps
  end

  private
    def usd(amount) = Money.new(amount, "USD")

    def missing_quotes(day)
      %i[gold silver].map { |metal| Zakah::Gap.new(reason: :missing_metal_quote, subject: metal, on: day) }
    end

    def breakdown(total:, debt: 0, surplus: 0, gaps: [])
      Zakah::NetWealth::Breakdown.new(
        lines: [], zakatable_total: total && usd(total), eligible_debt: debt && usd(debt),
        surplus_assets: surplus && usd(surplus), earned_interest: usd(0), interest_owed: usd(0), gaps: gaps
      )
    end

    def rules(method) = OpenStruct.new(debts: Zakah::Ruling.new(value: { method: method }, sources: []))

    def nisab_value(threshold, gaps: [])
      Zakah::Nisab::Value.new(threshold: threshold, basis: :silver, gold: nil, silver: nil,
                              gold_quote_on: nil, silver_quote_on: nil, gaps: gaps)
    end

    def hawl_status(complete:, anniversary_on:, gaps: [])
      Zakah::Hawl::Status.new(found_start_on: nil, confirmed_start_on: nil, anniversary_on: anniversary_on,
                              complete: complete, gaps: gaps)
    end

    def result_for(net:, nisab:, hawl: hawl_status(complete: true, anniversary_on: Date.new(2026, 3, 1)))
      net_figure = Zakah::Figure.known(usd(net))
      comparison = Zakah::Calculator.compare(net: net_figure, nisab: nisab_value(usd(nisab)))
      Zakah::Calculator.result(hawl: hawl, comparison: comparison, net: net_figure, rules: @islamweb)
    end
end
