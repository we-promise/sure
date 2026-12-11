require "test_helper"

class Assistant::Function::PreviewTokenTest < ActiveSupport::TestCase
  # A rule tool that confirms its own write with a preview tool, as a
  # delete_rule would.
  class ConfirmRule < Assistant::Function
    include Assistant::Function::RuleSupport

    def self.name
      "confirm_rule"
    end

    def call(params = {})
      confirm_with_preview(
        params, preview_tool: PreviewConfirmRule.name,
        resolve: -> { [ find_rule(params["rule_id"]) ] }, preview: ->(rule) { { rule_id: rule.id } }
      ) { { success: true, done: true } }
    end
  end

  class PreviewConfirmRule < Assistant::Function
    include Assistant::Function::RuleSupport

    def self.name
      "preview_confirm_rule"
    end

    def call(params = {})
      rule = find_rule(params["rule_id"])
      preview_result(rule, { rule_id: rule.id }, for_tool: ConfirmRule.name)
    end
  end

  setup do
    @user = users(:family_admin)
    @rule = @user.family.rules.create!(
      resource_type: "transaction",
      conditions_attributes: [ { condition_type: "transaction_name", operator: "like", value: "zxq coffee" } ],
      actions_attributes: [ { action_type: "set_transaction_category", value: categories(:food_and_drink).id } ]
    )
    @tool = ConfirmRule.new(@user)
    @preview = PreviewConfirmRule.new(@user)
  end

  test "a rule tool accepts the token from its preview tool" do
    token = @preview.call("rule_id" => @rule.id)[:preview_token]

    assert_equal true, @tool.call("rule_id" => @rule.id, "preview_token" => token)[:done]
  end

  test "without a token a rule tool answers preview_required and names its preview tool" do
    result = @tool.call("rule_id" => @rule.id)

    assert_equal "preview_required", result[:error]
    assert_equal "preview_confirm_rule", result[:preview_tool]
    assert_nil result[:preview_token]
  end

  test "a rule tool refuses a token minted for apply_rule" do
    token = Assistant::Function::PreviewRule.new(@user).call("rule_id" => @rule.id)[:preview][:preview_token]
    assert token.present?

    assert_equal "preview_required", @tool.call("rule_id" => @rule.id, "preview_token" => token)[:error]
  end

  test "apply_rule refuses a token minted for another rule tool" do
    token = @preview.call("rule_id" => @rule.id)[:preview_token]

    result = Assistant::Function::ApplyRule.new(@user).call("rule_id" => @rule.id, "preview_token" => token)

    assert_equal "preview_required", result[:error]
    assert_not @rule.reload.active
  end
end
