require "test_helper"

# The panels at the top of Categories and Merchants: how new transactions get theirs.
class AutomaticStepsTest < ActionDispatch::IntegrationTest
  setup do
    @family = families(:dylan_family)
    sign_in users(:family_admin)
  end

  test "Categories shows its steps in the rules' order, and counts only active rules" do
    @family.rules.destroy_all
    @family.start_ai_rule!(:categorize)
    @family.add_classifier_rule!("bayes_categorize")
    @family.rules.create!(name: "Mine", resource_type: "transaction", active: true, actions_attributes: [ { action_type: "set_transaction_category", value: categories(:income).id } ])
    @family.rules.create!(name: "Off", resource_type: "transaction", active: false, actions_attributes: [ { action_type: "set_transaction_category", value: categories(:income).id } ])

    get categories_url

    assert_equal [ "Learned from your history", "AI", "Your rules" ], css_select("#automatic_categorize li").map { |li| li.at_css("label, p").text.strip }
    assert_select "#automatic_categorize", text: /1 active/
  end

  test "a rule that's off doesn't move the active one's place" do
    @family.rules.destroy_all
    mine = ->(name, active) { @family.rules.create!(name:, resource_type: "transaction", active:, actions_attributes: [ { action_type: "set_transaction_category", value: categories(:income).id } ]) }
    mine.("Off", false)
    @family.start_ai_rule!(:categorize)
    mine.("Mine", true)

    get categories_url

    assert_equal [ "AI", "Your rules", "Learned from your history" ], css_select("#automatic_categorize li").map { |li| li.at_css("label, p").text.strip }
  end

  test "Merchants shows the household's rules too, and offers to find websites" do
    transactions(:one).update_columns(merchant_id: ProviderMerchant.create!(name: "Shop", source: "ai").id)
    use_ai_routes

    get family_merchants_url

    assert_select "#automatic_detect_merchants li", 3
    assert_select "#automatic_detect_merchants form[action=?]", enhance_family_merchants_path
    assert_select "form[action=?]", enhance_family_merchants_path, count: 1
  end

  test "members and guests don't see the panels, and a member can still find websites" do
    ProviderMerchant.create!(name: "Shop", source: "ai").then { |merchant| transactions(:one).update_columns(merchant_id: merchant.id) }
    use_ai_routes
    [ users(:family_member), users(:intro_user) ].each do |user|
      sign_in user
      [ categories_url, family_merchants_url ].each do |url|
        get url
        assert_select "[id^=automatic_]", count: 0
      end
      assert_select "form[action=?]", enhance_family_merchants_path, count: user.guest? ? 0 : 1
    end
  end

  test "the history switch adds the rule when it's gone, else turns it off and on, redrawing the panel" do
    @family.classifier_rules("bayes_categorize").destroy_all

    history "bayes_categorize", "1"
    assert_select "turbo-stream[action=replace][target=automatic_categorize]"
    rule = @family.classifier_rules("bayes_categorize").sole
    assert rule.active?

    history "bayes_categorize", "0"
    assert_not rule.reload.active?

    history "fill_similar_merchants", "1"
    assert_select "turbo-stream[target=automatic_detect_merchants]"
  end

  test "the AI switch is the one on AI features: it says what it sends, adds a rule and redraws the panel" do
    use_ai_routes
    @family.withdraw_ai_consent!(:categorize)
    @family.ai_rules(:categorize).destroy_all
    get categories_url
    assert_select "#automatic_categorize", text: /Sends transaction names/
    assert_select "#automatic_categorize", text: /#{Regexp.escape(I18n.t("settings.ai.features.row.adds_rule"))}/

    patch settings_ai_features_url, params: { key: "categorize", on: 1, panel: 1 }, as: :turbo_stream

    assert_select "turbo-stream[target=automatic_categorize]"
    assert @family.reload.ai_consented?(:categorize)
    assert_equal :active, @family.ai_rule_state(:categorize)
  end

  test "without a provider the AI line says so and has no switch" do
    use_no_ai
    @family.withdraw_ai_consent!(:categorize)

    get categories_url
    assert_select "#ai_categorize", count: 0
    assert_select "#automatic_categorize", text: /Not set up/

    get settings_ai_features_url
    assert_select "main a[href=?]", categories_path, text: "Categories"
  end

  test "how often it was right shows only for a test of today's settings" do
    settings = @family.bayes_settings_object
    result = { "digest" => settings.digest, "current" => { "sweep" => [ { "threshold" => settings.threshold, "right" => 87, "wrong" => 13 } ] } }
    Family::BayesEvaluation.stubs(:cached).returns(result)
    get categories_url
    assert_select "#automatic_categorize", text: /Right 87% of the time/

    Family::BayesEvaluation.stubs(:cached).returns(result.merge("digest" => "old"))
    get categories_url
    assert_select "#automatic_categorize", text: /% of the time/, count: 0
  end

  test "the classifier's settings are off the menu, under Categories" do
    get settings_classifier_url
    assert_response :success
    assert_select "nav a[href=?]", settings_classifier_path, count: 0
    assert_select "nav a[href=?]", categories_path
  end

  private
    def history(action_type, active) = patch(rule_settings_classifier_url, params: { action_type:, active:, panel: 1 }, as: :turbo_stream)
end
