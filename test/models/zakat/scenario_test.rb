require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

class Zakat::ScenarioTest < ActiveSupport::TestCase
  include ZakatTestHelper

  setup do
    @user = zakat_user
    zakat_prices(@user, gold: 100, silver: 1)
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 20_000 })
    @dataset = Zakat::Dataset.new(user: @user)
  end

  test "another madhab is compared against the saved profile" do
    scenario = Zakat::Scenario.new(dataset: @dataset, base_profile: Zakat::Profile.new(madhab: "contemporary"), madhab: "hanafi")

    json = scenario.as_json

    assert_equal "contemporary", json[:baseline][:madhab]
    assert_equal "hanafi", json[:scenario][:madhab]
    assert json[:changed_rules].any? { |change| change[:topic] == "nisab_basis" }
  end

  test "hypothetical holdings are weighed like real accounts" do
    base = Zakat::Profile.new(madhab: "contemporary")
    scenario = Zakat::Scenario.new(dataset: @dataset, base_profile: base, holdings: [
      { treatment: "investment_gold", amount: 4_000 },
      { treatment: "jewelry", amount: 10_000 },
      { treatment: "debt", amount: 2_000 }
    ])

    assert_equal BigDecimal("22000"), scenario.zakatable_wealth
    assert_equal BigDecimal("550"), scenario.estimated_zakat
    assert_equal 50.0, scenario.as_json[:difference]
    assert_includes scenario.as_json[:notes], "hypothetical_holdings_assessed_on_assessment_date_only"
  end

  test "rule overrides change only the scenario" do
    base = Zakat::Profile.new(madhab: "shafii")
    scenario = Zakat::Scenario.new(dataset: @dataset, base_profile: base, overrides: { "jewelry" => "zakatable" },
                                   holdings: [ { treatment: "jewelry", amount: 1_000 } ])

    assert_equal "zakatable", scenario.profile.setting(:jewelry)
    assert_equal "exempt", base.setting(:jewelry)
    assert_equal 1.0, scenario.holding_lines.first[:weight]
  end

  test "invalid holdings are ignored" do
    scenario = Zakat::Scenario.new(dataset: @dataset, base_profile: Zakat::Profile.new(madhab: "contemporary"),
                                   holdings: [ { treatment: "yacht", amount: 1 }, { treatment: "cash", amount: -5 } ])

    assert_empty scenario.holdings
  end
end
