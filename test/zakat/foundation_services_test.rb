require 'minitest/autorun'
require_relative '../../app/models/zakat/foundation_services'
class FoundationServicesTest < Minitest::Test
  S = Zakat::FoundationServices
  C = Zakat::FoundationContract
  D = Date.new(2026,12,4)
  def test_ownership; assert_equal BigDecimal('25'), S.owned_amount(balance: '100', percentage: '25'); end
  def test_invalid_ownership; assert_raises(ArgumentError) { S.owned_amount(balance: '100', percentage: '101') }; end
  def test_float; assert_raises(ArgumentError) { C.decimal(0.1) }; end
  def test_nonfinite; assert_raises(ArgumentError) { C.decimal('NaN') }; end
  def test_currency; assert_raises(ArgumentError) { C.currency('usd') }; end
  def test_balance; assert_equal BigDecimal('12'), S.balance_on(records: [{date: D,currency: 'USD',amount: '12'}],date: D,currency: 'USD'); end
  def test_missing_balance; assert_raises(S::Incomplete) { S.balance_on(records: [],date: D,currency: 'USD') }; end
  def test_missing_nisab; assert_raises(S::Incomplete) { S.nisab_on(records: [],date: D,currency: 'USD',basis: 'gold') }; end
  def test_nisab; assert_equal BigDecimal('100'), S.nisab_on(records: [{currency: 'USD',basis: 'gold',effective_from: D,verified: true,source: 'fixture',amount: '100'}],date: D,currency: 'USD',basis: 'gold'); end
  def test_rules; assert_raises(S::Incomplete) { S.rules_for(registry: {},madhhab: 'hanafi',version: '1') }; end
  def test_unknown_asset; assert_equal 'unsupported', S.classify(asset_type: 'unknown',rules: {verified: true}); end
  def test_scope; scope = Object.new; def scope.find(id); raise KeyError unless id == 'owned'; id; end; assert_raises(KeyError) { S.read_account(scope: scope,account_id: 'other') }; end
  def test_settings; C::MADHHABS.each { |m| assert_equal m,C.settings(madhhab: m,base_currency: 'USD',assessment_date: D,rules_version: '1',nisab_basis: 'gold')[:madhhab] }; end
end
