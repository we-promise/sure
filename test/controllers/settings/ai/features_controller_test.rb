require "test_helper"

class Settings::Ai::FeaturesControllerTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
  end

  test "the page lists the six rows in order, each with what it sends and where it may go" do
    get settings_ai_features_url

    assert_response :ok
    assert_equal %w[chat categorize detect_merchants bill_setup extract_pdf embed],
                 css_select("div[id]").map { _1["id"] } & Ai::Routes::CONSENT_ROWS.map(&:to_s)
    assert_select "#categorize li", text: I18n.t("ai.sends.transaction_notes")
    assert_select "#categorize", text: /#{Regexp.escape(I18n.t("settings.ai.locations.cloud"))}/
    assert_select "#categorize", text: /#{Regexp.escape(I18n.t("settings.ai.features.row.agreed_upgrade"))}/
  end

  test "turning a background row on records what it sends now and emails the other members, not the admin" do
    @family.update!(ai_consents: {})

    assert_enqueued_emails @family.users.where(active: true).count - 1 do
      patch settings_ai_features_url, params: { key: "categorize", on: "1" }
    end

    assert_redirected_to settings_ai_features_url
    entry = @family.reload.ai_consents["categorize"]
    assert_equal Ai::Routes.sends_for(:categorize).map(&:to_s), entry["sends"]
    assert_equal users(:family_admin).id, entry["by"]
    assert Ai.available?(:categorize, family: @family)
  end

  test "turning a member's row on emails no one" do
    @family.update!(ai_consents: {})

    assert_no_enqueued_emails do
      patch settings_ai_features_url, params: { key: "chat", on: "1" }
    end
    assert @family.reload.ai_consented?(:chat)
  end

  test "turning chat off leaves the other rows on" do
    patch settings_ai_features_url, params: { key: "chat", on: "0" }

    @family.reload
    assert_not @family.ai_consented?(:chat)
    (Ai::Routes::CONSENT_ROWS - %i[chat]).each { assert @family.ai_consented?(_1), _1 }
  end

  test "turn on all is offered while every row is off and turns on all six, indexing stored documents" do
    get settings_ai_features_url
    assert_select "button", text: I18n.t("settings.ai.features.show.turn_on_all"), count: 0

    @family.update!(ai_consents: {})
    get settings_ai_features_url
    assert_select "button", text: I18n.t("settings.ai.features.show.turn_on_all")

    assert_enqueued_with(job: IndexStoredStatementsJob) do
      patch settings_ai_features_url, params: { all: "1" }
    end
    assert_equal Ai::Routes::CONSENT_ROWS.map(&:to_s).sort, @family.reload.ai_consents.keys.sort
  end

  test "a row that sends more than was agreed shows what it adds and is turned back on by review" do
    @family.update!(ai_consents: @family.ai_consents.merge("bill_setup" => { "sends" => %w[transaction_dates], "at" => Time.current.iso8601, "by" => nil }))

    get settings_ai_features_url
    assert_select "#bill_setup", text: /#{Regexp.escape(I18n.t("ai.sends.bill_configuration"))}/
    assert_select "#bill_setup button", text: I18n.t("settings.ai.features.row.review")
    assert_select "#bill_setup button", text: I18n.t("settings.ai.features.row.turn_off")

    patch settings_ai_features_url, params: { key: "bill_setup", on: "1" }
    assert @family.reload.ai_consent_covers?(:bill_setup, Ai::Routes.sends_for(:bill_setup))
  end

  test "a row turned on by someone since gone from the household says a former member did" do
    @family.update!(ai_consents: @family.ai_consents.merge("chat" => { "sends" => Ai::Routes.sends_for(:chat).map(&:to_s), "at" => "2026-12-01T00:00:00Z",
                                                                        "by" => SecureRandom.uuid }))

    get settings_ai_features_url

    assert_select "#chat", text: /#{Regexp.escape(I18n.t("settings.ai.features.row.agreed_former_member", date: I18n.l(Date.new(2026, 12, 1), format: :long)))}/
  end

  test "documents' catch-up is queued even when a member's mail can't be" do
    @family.update!(ai_consents: {})
    ActionMailer::MessageDelivery.any_instance.stubs(:deliver_later).raises(StandardError, "mail down")

    assert_enqueued_with(job: IndexStoredStatementsJob) do
      assert_raises(StandardError) { @family.turn_on_ai_features!(Ai::Routes::CONSENT_ROWS, by: users(:family_admin)) }
    end
  end

  test "an unknown row is refused" do
    patch settings_ai_features_url, params: { key: "shadow_categorize", on: "1" }

    assert_equal I18n.t("settings.ai.features.update.invalid"), flash[:alert]
  end

  test "the chat mode is offered only when the chat route lists an agent" do
    get settings_ai_features_url
    assert_select "#chat option[value=external]"

    AiRoute.where(feature: "chat", ai_model: ai_models(:openclaw)).destroy_all
    patch settings_ai_features_url, params: { family: { assistant_type: "external" } }
    assert_equal "builtin", @family.reload.assistant_type

    get settings_ai_features_url
    assert_select "select[name='family[assistant_type]']", count: 0
  end

  test "the trace host is named in Langfuse content mode" do
    with_env_overrides LANGFUSE_PUBLIC_KEY: "pk", LANGFUSE_SECRET_KEY: "sk", LANGFUSE_HOST: "https://langfuse.example.test" do
      get settings_ai_features_url
    end

    assert_match "Also traced to: langfuse.example.test", response.body
  end

  test "a member can't change it" do
    sign_in users(:family_member)

    patch settings_ai_features_url, params: { key: "chat", on: "0" }

    assert_redirected_to accounts_url
    assert @family.reload.ai_consented?(:chat)
  end
end
