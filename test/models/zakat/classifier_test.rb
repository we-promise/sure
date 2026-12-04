require "test_helper"

class Zakat::ClassifierTest < ActiveSupport::TestCase
  FakeAccount = Struct.new(:accountable_type, :subtype)
  FakeSetting = Struct.new(:category, :trade_intent_at_acquisition)

  def category(type, subtype = nil, setting = nil)
    Zakat::Classifier.category_for(FakeAccount.new(type, subtype), setting)
  end

  test "defaults by account type and subtype" do
    assert_equal "cash", category("Depository", "checking")
    assert_equal "cash", category("Depository", "cd")
    assert_equal "crypto", category("Crypto", "wallet")
    assert_equal "gold_savings", category("Investment", "gold")
    assert_equal "gold_savings", category("Investment", "gold_etf")
    assert_equal "retirement", category("Investment", "pension")
    assert_equal "investment_long_term", category("Investment", "brokerage")
    assert_equal "residence", category("Property", "single_family_home")
    assert_equal "rental", category("Property", "investment_property")
    assert_equal "long_term_property", category("Property", "plot")
    assert_equal "personal_use", category("Vehicle")
    assert_equal "debt_current", category("CreditCard", "credit_card")
    assert_equal "debt_current", category("OtherLiability")
    assert_equal "debt_long_term", category("Loan", "mortgage")
    assert_nil category("OtherAsset")
  end

  test "intent to sell at purchase turns shares and land into trade" do
    assert_equal "investment_trading", category("Investment", "brokerage", FakeSetting.new(nil, true))
    assert_equal "trade_goods", category("Property", "plot", FakeSetting.new(nil, true))
  end

  test "the user's category wins" do
    assert_equal "gold_jewelry", category("OtherAsset", nil, FakeSetting.new("gold_jewelry", false))
  end
end
