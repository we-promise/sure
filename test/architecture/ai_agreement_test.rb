require "test_helper"

# In every supported setup, each place that shows or starts an AI feature gives the same answer
# as Ai.available?.
class AiAgreementTest < ActionDispatch::IntegrationTest
  include AiLegacySetups
  include BillsHelper
  include InsightsHelper

  setup do
    sign_in @user = users(:family_admin)
    @family = @user.family
    @family.update!(assistant_type: "builtin")
    merchant = ProviderMerchant.create!(name: "Agreement Test Shop", source: "plaid")
    transactions(:one).update_columns(merchant_id: merchant.id)
  end

  test "every entry point agrees with the router in every setup" do
    SETUPS.each_key do |id|
      with_self_hosting do
        in_ai_setup(id, family: @family) do
          Current.session = @user.sessions.order(:created_at).last
          answers(id).each do |entry, (feature, shown)|
            routed = Ai.available?(feature, family: @family, user: @user)
            next if shown == routed

            flunk "#{id} (#{SETUPS[id].first}): #{entry} says #{shown ? "available" : "unavailable"}, the router says #{routed}"
          end
        end
      end
    end
  end

  private
    # entry point => [feature, whether it's shown or offered]
    def answers(id)
      get family_merchants_path
      assert_response :success, id
      enhance_shown = response.body.include?(enhance_family_merchants_path)

      get new_import_path
      document_upload_shown = css_select("form[data-turbo-frame=_top][data-controller~=auto-submit-form] input[type=file][data-auto-submit-form-target=auto]").size > 1

      offered = Rule::Registry::TransactionResource.new(Rule.new(family: @family, resource_type: "transaction")).action_executors.map(&:key)
      tools = Assistant.function_classes(@user)
      diagnostic = Assistant::Function::GetUncategorizedTransactions.new(@user).call.fetch(:enrichment)

      {
        enhance_button: [ :enhance_merchants, enhance_shown ],
        categorize_rule_action: [ :categorize, offered.include?("auto_categorize") ],
        detect_merchants_rule_action: [ :detect_merchants, offered.include?("auto_detect_merchants") ],
        document_upload: [ :embed, document_upload_shown ],
        mcp_import_bank_statement: [ :extract_pdf, tools.include?(Assistant::Function::ImportBankStatement) ],
        uncategorized_categorize_diagnostic: [ :categorize, diagnostic[:llm_routes][:categorize] ],
        uncategorized_diagnostic: [ :detect_merchants, diagnostic[:llm_routes][:detect_merchants] ],
        chat_page: [ :chat, @user.reload.ai_enabled? ],
        dig_in: [ :chat, insight_dig_in_available?(Insight.new(family: @family)) ],
        bills_chat: [ :chat, bills_ai_chat_available? ]
      }
    end
end
