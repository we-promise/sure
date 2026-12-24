require "application_system_test_case"

class Settings::AiFeaturesTest < ApplicationSystemTestCase
  setup do
    # A busy machine can hold a fresh test server's first requests for over 5 s.
    Capybara.default_max_wait_time = 20
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @family.update!(ai_consents: {})
    # The fixture is named after its job, which reads oddly in screenshots.
    ai_endpoints(:embed).update!(name: "ollama")
    sign_in @admin
  end

  test "a family admin turns Categories on with one switch, keeping what's typed elsewhere, then Chat on and off" do
    visit_ready settings_ai_features_path
    assert_button I18n.t("settings.ai.features.overview.turn_on_all")
    capture "features-all-off"
    fill_in "family_ai_own_cost_cap", with: "7"

    within("#categorize") { find("label", text: "Categories").click }
    assert_text I18n.t("settings.ai.features.update.turned_on.one", feature: "Categories")
    within("#categorize") { assert_text "Sent to" }
    assert_field "family_ai_own_cost_cap", with: "7"
    assert_equal @admin.id, @family.reload.ai_consents.dig("categorize", "by")
    assert_equal :active, @family.ai_rule_state(:categorize)

    within("#chat") { find("label", text: "Chat", exact_text: true).click }
    within("#chat") { assert_text "gpt-4.1-mini" }
    capture "features-chat-on"
    resize_to_phone
    assert_operator evaluate_script("document.documentElement.scrollWidth"), :<=, 375
    capture "phone-features-consent"
    page.driver.browser.manage.window.resize_to(1400, 1400)
    visit_ready root_path
    assert_selector "[data-action='app-layout#toggleRightSidebar']"

    visit_ready settings_ai_features_path
    within("#chat") { find("label", text: "Chat", exact_text: true).click }
    assert_text I18n.t("settings.ai.features.update.turned_off", feature: "Chat")
    visit_ready root_path
    assert_no_selector "[data-action='app-layout#toggleRightSidebar']"
    assert_not @family.reload.ai_consented?(:chat)
    assert @family.ai_consented?(:categorize)
  end

  test "a family admin turns comparisons on, moves older document copies and keeps uploads" do
    @family.consent_ai!(%i[categorize embed], by: @admin)
    @family.family_documents.delete_all
    @family.family_documents.create!(filename: "lease.pdf", provider_file_id: "file-old", status: "ready",
                                     metadata: { "store_id" => "vs-old", "indexed_with" => "pgvector:openai/text-embedding-3-small" })
    @family.update!(vector_store_id: "vs-new", vector_store_identity: Ai::Embeddings.identity(@family))

    visit_ready settings_ai_features_path
    within("#shadow_categorize") { find("label", text: I18n.t("settings.ai.features.comparison.label")).click }
    assert_text I18n.t("settings.ai.features.update.turned_on.one", feature: "Categories comparison")
    assert @family.reload.ai_consented?(:shadow_categorize)
    capture "features-comparison"

    visit_ready settings_ai_documents_path
    assert_text "1 document was indexed with text-embedding-3-small on openai"
    within("#ai_file_retention") { find("label", text: I18n.t("settings.ai.documents.retention.ai_keep_document_files")).click }
    assert_text I18n.t("settings.ai.documents.retention.saved")
    assert @family.reload.ai_keep_document_files?
    capture "documents-older"

    click_button I18n.t("settings.ai.documents.older.delete")
    within("#confirm-dialog") do
      assert_text I18n.t("settings.ai.documents.older.delete_body")
      find("button[value='confirm']:not([hidden])").click
    end
    assert_text I18n.t("settings.ai.documents.delete_older.queued")
  end

  test "every control on the page has a name of its own" do
    @family.consent_ai!(Ai::Routes::PAGE_FEATURES, by: @admin)
    visit_ready settings_ai_features_path

    names = all("main button, main input:not([type=hidden]), main select", visible: :all).map { _1.native.accessible_name }
    assert_not_empty names
    assert names.all?(&:present?), "a control has no name"
    assert_empty names.tally.select { |_, count| count > 1 }
  end

  test "a family admin turns AI off for a member, who is told so in chat" do
    @family.consent_ai!(:chat, by: @admin)
    member = users(:family_member)
    visit_ready settings_ai_features_path

    within("#members") { find("label[for='#{ActionView::RecordIdentifier.dom_id(member, :ai_allowed)}']", match: :first).click }
    assert_text I18n.t("settings.ai.members.update.blocked", name: member.display_name)
    find("#members").scroll_to(:center)
    capture "features-members"

    Capybara.reset_sessions!
    sign_in member
    visit_ready chats_path
    assert_text I18n.t("ai.availability.blocked_by_admin.member")
    assert_no_button I18n.t("chats.ai_consent.enable_button")
  end
end
