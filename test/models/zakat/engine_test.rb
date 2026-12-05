require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::EngineTest < ActiveSupport::TestCase
  include ZakatTestData

  setup do
    @user = users(:empty)
    @ending = Date.current - 2
    @account = create_zakat_cash(@user, closing_on: @ending)
    sync_zakat_account(@account)
    save_zakat_period(@user, @account, @ending, policy: synthetic_zakat_policy(debt_treatment: :confirmed_principal))
    @input = read_zakat(@user, @ending)
  end

  test "uses the whole qualifying cash base and applies joint ownership and exclusions once" do
    zakat_writer(@user, @ending).save_asset(@account.id, confirmed_zakat_cash.merge(ownership_status: "joint_confirmed",
      ownership_share: "0.8", prohibited_remaining_amount: "1000"))
    result = calculate_zakat(@user, @ending)

    assert_equal :eligible, result.eligibility_status
    assert_equal BigDecimal("5950"), result.nisab
    assert_equal BigDecimal("8600"), result.net_zakatable
    assert_equal BigDecimal("215"), result.estimated_amount
    assert_nil result.confirmed_due_amount
    assert_equal :not_tracked, result.payment_status
  end

  test "uses each endpoint threshold and accepts equality at both endpoints" do
    policy = @input.policy
    ending = @input.threshold_facts.find { |fact| fact.as_of == @ending }
    start = @input.threshold_facts.find { |fact| fact.as_of == @ending - 354 }
    ending = adjust_quote(ending, "20")
    result = Zakat::Engine.new.call(@input.with(threshold_facts: [ start, ending ]))
    assert_equal BigDecimal("11900"), result.nisab
    assert_equal BigDecimal("300"), result.estimated_amount

    exact = policy.with(weights: { silver: BigDecimal("1000") })
    result = Zakat::Engine.new.call(@input.with(policy: exact, threshold_facts: [ start, adjust_quote(ending, "12") ]))
    assert_equal :eligible, result.eligibility_status
    assert_equal BigDecimal("300"), result.estimated_amount
  end

  test "distinguishes confirmed depletion, unknown continuity and a duplicate component" do
    engine = Zakat::Engine.new
    assert_equal BigDecimal("300"), engine.call(@input).estimated_amount

    depleted = engine.call(@input.with(eligibility: @input.eligibility.with(continuity: "confirmed_depletion")))
    assert_equal :not_eligible, depleted.eligibility_status
    assert_includes depleted.reason_codes, :complete_depletion
    unknown = engine.call(@input.with(eligibility: @input.eligibility.with(continuity: "unknown")))
    assert_equal :needs_review, unknown.eligibility_status
    assert_nil unknown.estimated_amount
    assert_not_includes unknown.reason_codes, :complete_depletion

    duplicate = engine.call(@input.with(items: @input.items + @input.items))
    assert_includes duplicate.reason_codes, :duplicate_component
    assert_nil duplicate.supported_subtotal

    empty = @input.items.sole.with(source_amount: BigDecimal("0"), normalized_amount: BigDecimal("0"))
    contradicted = engine.call(@input.with(items: [ empty ]))
    assert_equal :needs_review, contradicted.eligibility_status
    assert_includes contradicted.reason_codes, :continuity_contradicted
  end

  test "subtracts one already-attributable principal and rejects a duplicate obligation" do
    cash = @input.items.sole
    debt = Zakat::Contract::Liability.new(source_key: "fixture-liability", obligation_key: "fixture-obligation", as_of: @ending,
      currency: "USD", ownership_share: BigDecimal("0.5"), remaining_principal: BigDecimal("10000"),
      remaining_attributable_principal: BigDecimal("5000"), confirmed_eligible_amount: BigDecimal("3000"),
      normalized_eligible_amount: BigDecimal("3000"), policy_id: @input.policy_id, rule_version: @input.rule_version,
      payment_links: [], fx: cash.fx, evidence: [ cash.evidence.last.with(reference: "Synthetic principal statement") ],
      data_state: :usable, issues: [])
    assessed = Zakat::Engine.new.call(@input.with(liabilities: [ debt ]))
    assert_equal BigDecimal("9000"), assessed.net_zakatable
    assert_equal BigDecimal("225"), assessed.estimated_amount

    duplicate = Zakat::Engine.new.call(@input.with(liabilities: [ debt, debt.with(source_key: "duplicate-link") ]))
    assert_includes duplicate.reason_codes, :duplicate_obligation
    assert_nil duplicate.net_zakatable
  end

  private
    def adjust_quote(fact, amount)
      price = BigDecimal(amount)
      fact.with(quotes: [ fact.quotes.sole.with(price_per_gram: price, normalized_price_per_gram: price) ])
    end
end
