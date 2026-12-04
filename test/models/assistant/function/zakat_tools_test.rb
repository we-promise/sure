require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

class Assistant::Function::ZakatToolsTest < ActiveSupport::TestCase
  include ZakatTestHelper

  setup do
    @user = zakat_user
    zakat_prices(@user, gold: 100, silver: 1)
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 20_000 })
  end

  test "zakat tools are preview-only and read-only" do
    tools = [
      Assistant::Function::GetZakat, Assistant::Function::ExplainZakatRule,
      Assistant::Function::CompareZakatMadhabs, Assistant::Function::SimulateZakat
    ]

    tools.each do |tool|
      assert_includes Assistant::PREVIEW_FUNCTION_CLASSES, tool
      assert_not tool.new(@user).to_definition[:strict]
      assert_equal "object", tool.new(@user).params_schema[:type]
    end
  end

  test "get_zakat matches the zakat page" do
    ZakatProfile.create!(user: @user, madhab: "contemporary")

    result = Assistant::Function::GetZakat.new(@user).call

    assert_equal :due, result[:status]
    assert_equal 500.0, result[:zakat_due]
    assert result[:line_items].all? { |line| line[:rule_id].present? }
    assert result.key?(:in_kind)
  end

  test "get_zakat can preview another madhab without saving it" do
    result = Assistant::Function::GetZakat.new(@user).call("madhab" => "hanafi", "include_lines" => false)

    assert_equal "hanafi", result[:madhab]
    assert_not result.key?(:line_items)
    assert_nil ZakatProfile.find_by(user: @user)
  end

  test "explain_zakat_rule explains a rule with its alternatives and sources" do
    result = Assistant::Function::ExplainZakatRule.new(@user).call("rule_id" => "JWL-EXEMPT")

    assert_equal "jewelry", result[:topic]
    assert_equal %w[JWL-EXEMPT JWL-ZAKAT], result[:options].map { |o| o[:id] }.sort
    assert result[:options].all? { |o| o[:sources].any? }
    assert_equal "JWL-ZAKAT", result[:madhab_defaults]["hanafi"]
  end

  test "explain_zakat_rule without arguments lists the user's choices" do
    result = Assistant::Function::ExplainZakatRule.new(@user).call

    assert_equal Zakat::Profile::DEFAULT_MADHAB, result[:madhab]
    assert_equal Zakat::Rulebook.instance.topic_keys.size, result[:topics].size
  end

  test "compare_zakat_madhabs returns every school" do
    result = Assistant::Function::CompareZakatMadhabs.new(@user).call

    assert_equal Zakat::Profile::MADHABS.sort, result[:columns].map { |c| c[:madhab] }.sort
    assert result[:differences].any?
  end

  test "simulate_zakat adds hypothetical holdings without saving anything" do
    assert_no_difference -> { ZakatProfile.count } do
      result = Assistant::Function::SimulateZakat.new(@user).call(
        "holdings" => [ { "treatment" => "cash", "amount" => 4000 } ]
      )

      assert_equal 100.0, result[:difference]
      assert_equal 600.0, result[:scenario][:zakat]
    end
  end
end
