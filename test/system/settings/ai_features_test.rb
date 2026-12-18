require "application_system_test_case"

class Settings::AiFeaturesTest < ApplicationSystemTestCase
  setup do
    # A busy machine can hold a fresh test server's first requests for over 5 s.
    Capybara.default_max_wait_time = 20
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @family.update!(ai_consents: {})
    sign_in @admin
  end

  test "a family admin turns Categories on, sees where it may go, and turns Chat off and on again" do
    visit settings_ai_features_path
    assert_button I18n.t("settings.ai.features.show.turn_on_all")
    capture "features-all-off"

    within("#categorize") { click_button I18n.t("settings.ai.features.row.turn_on") }
    assert_selector "#confirm-dialog[open]"
    within("#confirm-dialog") do
      assert_text I18n.t("ai.sends.transaction_notes")
      find("button[value='confirm']:not([hidden])").click
    end
    assert_text I18n.t("settings.ai.features.update.turned_on.one", feature: I18n.t("ai.consent_rows.categorize"))
    within("#categorize") do
      assert_text I18n.t("settings.ai.features.row.state.on")
      assert_text I18n.t("settings.ai.locations.cloud")
    end
    assert_equal @admin.id, @family.reload.ai_consents.dig("categorize", "by")
    capture "features-categories-on"

    within("#chat") { click_button I18n.t("settings.ai.features.row.turn_on") }
    assert_selector "#confirm-dialog[open]"
    within("#confirm-dialog") { find("button[value='confirm']:not([hidden])").click }
    within("#chat") { assert_button I18n.t("settings.ai.features.row.turn_off") }
    capture "features-chat-on"
    visit root_path
    assert_selector "[data-action='app-layout#toggleRightSidebar']"

    visit settings_ai_features_path
    within("#chat") { click_button I18n.t("settings.ai.features.row.turn_off") }
    assert_text I18n.t("settings.ai.features.update.turned_off", feature: I18n.t("ai.consent_rows.chat"))
    visit root_path
    assert_no_selector "[data-action='app-layout#toggleRightSidebar']"
    assert_not @family.reload.ai_consented?(:chat)
    assert @family.ai_consented?(:categorize)
  end

  test "a family admin turns comparisons on under Categories, moves older document copies and keeps uploads" do
    @family.consent_ai!(%i[categorize embed], by: @admin)
    @family.family_documents.delete_all
    @family.family_documents.create!(filename: "lease.pdf", provider_file_id: "file-old", status: "ready",
                                     metadata: { "store_id" => "vs-old", "indexed_with" => "pgvector:openai/text-embedding-3-small" })
    @family.update!(vector_store_id: "vs-new", vector_store_identity: Ai::Embeddings.identity(@family))

    visit settings_ai_features_path
    within("#shadow_categorize") { click_button I18n.t("settings.ai.features.row.turn_on") }
    within("#confirm-dialog") { find("button[value='confirm']:not([hidden])").click }
    within("#shadow_categorize") { assert_button I18n.t("settings.ai.features.row.turn_off") }
    assert @family.reload.ai_consented?(:shadow_categorize)
    capture "features-shadow-on"

    within("#older_documents") do
      assert_text "1 document was indexed with text-embedding-3-small on openai"
      assert_text I18n.t("settings.ai.features.documents.not_kept.one")
    end
    within("#ai_file_retention") { find("label[for='family_ai_keep_document_files']").click }
    assert_text I18n.t("settings.ai.features.update.files_saved")
    assert @family.reload.ai_keep_document_files?
    capture "features-documents"

    within("#older_documents") { click_button I18n.t("settings.ai.features.documents.delete") }
    within("#confirm-dialog") do
      assert_text I18n.t("settings.ai.features.documents.delete_body")
      find("button[value='confirm']:not([hidden])").click
    end
    assert_text I18n.t("settings.ai.features.delete_older_documents.queued")
  end

  test "a family admin turns AI off for a member, who is told so in chat" do
    @family.consent_ai!(:chat, by: @admin)
    member = users(:family_member)
    visit settings_ai_features_path

    within("#members") { find("label[for='#{ActionView::RecordIdentifier.dom_id(member, :ai_allowed)}']").click }
    assert_text I18n.t("settings.ai.members.update.blocked", name: member.display_name)
    find("#members").scroll_to(:center)
    capture "features-members"

    Capybara.reset_sessions!
    sign_in member
    visit chats_path
    assert_text I18n.t("ai.availability.blocked_by_admin.member")
    assert_no_button I18n.t("chats.ai_consent.enable_button")
  end
end
