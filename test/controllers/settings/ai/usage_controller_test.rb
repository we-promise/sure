require "test_helper"

class Settings::Ai::UsageControllerTest < ActionDispatch::IntegrationTest
  test "admin can view family LLM usage" do
    sign_in users(:family_admin)
    get settings_ai_usage_path
    assert_response :success
    assert_includes response.body, I18n.t("settings.ai.usage.show.cost_estimates_prices").split(".").first
  end

  test "usage shows one row per call, which opens to show its requests" do
    travel_to Time.utc(2026, 6, 15, 12)
    family = users(:family_admin).family
    call_id = SecureRandom.uuid
    attributes = { provider: "openai", model: "gpt-4.1", operation: "bill_setup", prompt_tokens: 100, completion_tokens: 10, total_tokens: 110 }
    family.llm_usages.create!(**attributes, call_id:, status: "failed", metadata: { "error" => "Service unavailable" }, created_at: 2.minutes.ago)
    family.llm_usages.create!(**attributes, call_id:, status: "succeeded", created_at: 1.minute.ago)

    sign_in users(:family_admin)
    get settings_ai_usage_path

    assert_response :success
    assert_select "#usage-calls tbody tr", 1
    assert_select "#usage-calls tbody tr details", 1
    assert_includes response.body, I18n.t("settings.ai.usage.requests.summary", count: 2)
    assert_includes response.body, "Service unavailable"
    assert_includes response.body, I18n.t("settings.ai.usage.show.total_calls")
  end

  test "a month's first day starts when the limits' month does, whatever month it is now" do
    family = users(:family_admin).family
    family.update!(timezone: "America/New_York")
    family.llm_usages.create!(provider: "openai", model: "gpt-4.1", operation: "bill_setup", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2,
                              call_id: SecureRandom.uuid, status: "succeeded", created_at: Time.utc(2026, 6, 1, 2))
    sign_in users(:family_admin)

    [ Time.utc(2026, 6, 15), Time.utc(2026, 7, 15) ].each do |now|
      travel_to now
      get settings_ai_usage_path(start_date: "2026-06-01", end_date: "2026-06-01")
      assert_select "#usage-calls tbody tr", 1
    end
  end

  test "a whole month ends when the limits' month does" do
    family = users(:family_admin).family
    family.update!(timezone: "America/New_York")
    [ Time.utc(2026, 6, 30, 23), Time.utc(2026, 7, 1, 2) ].each do |created_at|
      family.llm_usages.create!(provider: "openai", model: "gpt-4.1", operation: "bill_setup", prompt_tokens: 1, completion_tokens: 1, total_tokens: 2,
                                call_id: SecureRandom.uuid, status: "succeeded", created_at:)
    end
    sign_in users(:family_admin)
    travel_to Time.utc(2026, 7, 15)

    get settings_ai_usage_path(start_date: "2026-06-01", end_date: "2026-06-30")

    assert_select "#usage-calls tbody tr", 1
  end

  test "a cancelled call of one request says so" do
    users(:family_admin).family.llm_usages.create!(provider: "openai", model: "gpt-4.1", operation: "bill_setup", prompt_tokens: 100,
                                                   completion_tokens: 0, total_tokens: 100, status: "cancelled")

    sign_in users(:family_admin)
    get settings_ai_usage_path

    assert_select "#usage-calls tbody tr td", text: /#{I18n.t("settings.ai.usage.show.cancelled")}/
  end

  test "non-admin member cannot view family LLM usage" do
    sign_in users(:family_member)
    get settings_ai_usage_path
    assert_redirected_to accounts_path
    assert_equal I18n.t("shared.require_admin"), flash[:alert]
  end

  test "guest cannot view family LLM usage" do
    sign_in users(:intro_user)
    get settings_ai_usage_path
    assert_redirected_to accounts_path
    assert_equal I18n.t("shared.require_admin"), flash[:alert]
  end

  test "a failed call of one request opens to show its error" do
    usage(status: "failed", metadata: { "error" => "Service unavailable", "http_status_code" => 503 })

    sign_in users(:family_admin)
    get settings_ai_usage_path

    assert_select "#usage-calls details li", text: /HTTP 503.*Service unavailable/m
  end

  test "each feature on each model shows, priced or not, shadow runs apart" do
    usage(operation: "categorize", model: "opus", estimated_cost: 2)
    usage(operation: "categorize", model: "haiku", estimated_cost: 0.5)
    usage(operation: "shadow_categorize", model: "opus", estimated_cost: 1)
    usage(operation: "chat", provider: "gpu", model: "qwen3", estimated_cost: nil)

    sign_in users(:family_admin)
    get settings_ai_usage_path

    rows = css_select("#usage-breakdown tbody tr").map { |row| row.css("th, td").first(2).map { _1.text.strip } + [ row.css("td")[4].text.strip ] }
    categories, shadow, chat = %w[categorize shadow_categorize chat].map { I18n.t("ai.consent_rows.#{_1}") }
    assert_equal [ [ categories, "openai / opus", "$2.00" ], [ shadow, "openai / opus", "$1.00" ],
                   [ categories, "openai / haiku", "$0.5000" ], [ chat, "gpu / qwen3", "N/A" ] ], rows
  end

  test "spend on the household's own key is shown apart, once there is any" do
    usage(estimated_cost: 3.10)
    sign_in users(:family_admin)

    get settings_ai_usage_path
    assert_not_includes response.body, I18n.t("settings.ai.usage.show.our_key")

    usage(estimated_cost: 8.40, family_key: true)
    get settings_ai_usage_path
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.usage.show.cost_by_key", server: "$3.10", own: "$8.40"))
    assert_select "#usage-calls tbody tr", text: /#{I18n.t("settings.ai.usage.show.our_key")}/, count: 1
  end

  test "spend on our keys is unknown, not zero, when none of it has a price" do
    usage(estimated_cost: nil, family_key: true)

    sign_in users(:family_admin)
    get settings_ai_usage_path

    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.usage.show.cost_by_key", server: "$0.00", own: "N/A"))
  end

  test "another household's usage never shows" do
    families(:empty).llm_usages.create!(**USAGE, model: "someone-elses-model")

    sign_in users(:family_admin)
    get settings_ai_usage_path

    assert_not_includes response.body, "someone-elses-model"
  end

  test "a limit that stops the household's calls is named" do
    limit = Ai::Spend::Limit.new(kind: :endpoint, name: "openai", cap: 5.0, spent: 5.0, resets_on: Date.new(2027, 1, 1))
    Family.any_instance.stubs(:ai_limits_reached).returns([ limit ])

    sign_in users(:family_admin)
    get settings_ai_usage_path

    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.keys.limit_reached", **limit.message_values))
  end

  test "each feature's cost is on its row, and the rows add up to the page and to this month's usage" do
    travel_to Time.utc(2026, 12, 15, 12) do
      usage(operation: "categorize", estimated_cost: 2)
      usage(operation: "shadow_categorize", estimated_cost: 0.5)
      usage(operation: "chat", estimated_cost: nil)
      usage(operation: "chat", estimated_cost: 40, created_at: Time.utc(2026, 11, 30, 23))
      sign_in users(:family_admin)

      get settings_ai_features_url
      assert_select "#ai_overview", text: /\$2\.50 this month/
      assert_select "#categorize", text: /\$2\.50/
      assert_select "#chat", text: /No price/

      get settings_ai_usage_url
      assert_select "input[name=start_date][value='2026-12-01']"
      assert_select "main", text: /\$2\.50/
      assert_select "main", text: /\$42/, count: 0
    end
  end

  test "the old addresses lead here, dates included" do
    sign_in users(:family_admin)

    get "/settings/llm_usage?start_date=2026-11-01&end_date=2026-11-30"
    assert_redirected_to settings_ai_usage_path(start_date: "2026-11-01", end_date: "2026-11-30")

    get "/settings/ai_prompts"
    assert_redirected_to "/settings/ai/features"
  end

  private
    USAGE = { provider: "openai", model: "gpt-4.1", operation: "bill_setup", prompt_tokens: 100, completion_tokens: 10, total_tokens: 110 }.freeze

    def usage(**attributes) = users(:family_admin).family.llm_usages.create!(**USAGE, **attributes)
end
