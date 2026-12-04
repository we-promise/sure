require 'minitest/autorun'
require_relative '../../../app/services/zakat/rule_classifier'
class Stage2RulesTest < Minitest::Test
  def setup
    @rules = Zakat::Rules::Shafii.new
    @classifier = Zakat::RuleClassifier.new(rules: @rules)
  end
  def test_policy
    assert_equal BigDecimal('0.025'), @rules.rate
    assert_equal BigDecimal('85'), @rules.gold_nisab_grams
    refute @rules.debt_deductible?
    assert_equal :hijri, @rules.hawl_calendar
    assert @rules.reset_hawl_below_nisab?
  end
  def test_categories
    {zakatable: %w[cash bank_account savings_account investment_gold], exempt: %w[personal_house personal_car], not_deductible: %w[credit_card_debt personal_loan_payable], needs_review: %w[stocks crypto receivables unknown]}.each do |status, kinds|
      kinds.each { |kind| assert_equal status, @classifier.call(kind: kind)[:status] }
    end
  end
  def test_jewelry
    assert_equal :needs_review, @classifier.call(kind: 'personal_jewelry')[:status]
    assert_equal :exempt, @classifier.call(kind: 'personal_jewelry', permissible_personal_use: true)[:status]
    assert_equal :needs_review, @classifier.call(kind: 'personal_jewelry', permissible_personal_use: false)[:status]
  end
  def test_currencies
    assert_equal %w[ILS JOD USD], Zakat::RuleClassifier::CURRENCIES
  end
end


