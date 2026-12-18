require "test_helper"

class Settings::Ai::FeaturesControllerTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper
  include ActiveJob::TestHelper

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
    patch settings_ai_features_url, params: { key: "search_documents", on: "1" }

    assert_equal I18n.t("settings.ai.features.update.invalid"), flash[:alert]
  end

  test "comparisons with a second model are the household's own switch under Categories, off by default" do
    @family.withdraw_ai_consent!(%i[shadow_categorize])
    families(:empty).withdraw_ai_consent!(%i[shadow_categorize])
    get settings_ai_features_url
    assert_select "#categorize #shadow_categorize button", text: I18n.t("settings.ai.features.row.turn_on")
    assert_select "#shadow_categorize", text: /#{Regexp.escape(I18n.t("settings.ai.features.shadow.no_rate"))}/

    assert_enqueued_emails(@family.users.where(active: true).where.not(id: users(:family_admin).id).count) do
      patch settings_ai_features_url, params: { key: "shadow_categorize", on: "1" }
    end
    assert @family.reload.ai_consented?(:shadow_categorize)
    assert_not families(:empty).reload.ai_consented?(:shadow_categorize), "another household is untouched"

    patch settings_ai_features_url, params: { key: "shadow_categorize", on: "0" }
    assert_not @family.reload.ai_consented?(:shadow_categorize)
    assert @family.ai_consented?(:categorize), "Categories stays on"
  end

  test "the switch isn't shown without a comparison route, nor while Categories is off" do
    AiRoute.where(feature: "shadow_categorize").delete_all
    get settings_ai_features_url
    assert_select "#shadow_categorize", count: 0

    use_ai_routes
    @family.withdraw_ai_consent!(%i[categorize])
    get settings_ai_features_url
    assert_select "#shadow_categorize", count: 0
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

  test "Documents lists older copies with what each action does, and queues it" do
    @family.family_documents.delete_all
    @family.family_documents.create!(filename: "lease.pdf", provider_file_id: "file-old", status: "ready",
                                     metadata: { "store_id" => "vs-old", "indexed_with" => "pgvector:openai/text-embedding-3-small+0123456789ab" })
    @family.family_documents.create!(filename: "lease.pdf", provider_file_id: "file-older", status: "error",
                                     metadata: { "store_id" => "vs-old", "indexed_with" => "pgvector:openai/text-embedding-3-small",
                                                 "cleanup_error" => "unsuccessful response" })
    @family.update!(vector_store_id: "vs-new", vector_store_identity: Ai::Embeddings.identity(@family))

    get settings_ai_features_url

    assert_select "#older_documents", text: /1 document was indexed with text-embedding-3-small on openai, with your household's key/
    assert_select "#older_documents", text: /1 file couldn't be deleted from an earlier store/
    assert_select "#older_documents", text: /can't be re-indexed because its file wasn't kept/
    assert_select "#older_documents button", text: I18n.t("settings.ai.features.documents.delete")
    assert_select "#older_documents button", text: I18n.t("settings.ai.features.documents.reindex"), count: 0

    assert_enqueued_with(job: OlderDocumentsJob, args: [ @family, "delete" ]) { post delete_older_documents_settings_ai_features_url }
    assert_redirected_to settings_ai_features_url(anchor: "embed")
    assert_enqueued_with(job: OlderDocumentsJob, args: [ @family, "reindex" ]) { post reindex_documents_settings_ai_features_url }
  end

  test "re-indexing is refused while Documents is off" do
    @family.withdraw_ai_consent!(%i[embed])

    assert_no_enqueued_jobs(only: OlderDocumentsJob) { post reindex_documents_settings_ai_features_url }
    assert_equal I18n.t("settings.ai.features.reindex_documents.unavailable"), flash[:alert]
  end

  test "Documents has the household's file retention switches, saved as they change" do
    get settings_ai_features_url

    assert_select "#ai_file_retention input[type=checkbox][name='family[ai_keep_statement_files]'][checked]"
    assert_select "#ai_file_retention input[type=checkbox][name='family[ai_keep_document_files]']:not([checked])"

    patch settings_ai_features_url, params: { family: { ai_keep_document_files: "1", ai_keep_statement_files: "0" } }

    assert_redirected_to settings_ai_features_url(anchor: "embed")
    assert_equal I18n.t("settings.ai.features.update.files_saved"), flash[:notice]
    assert @family.reload.ai_keep_document_files?
    assert_not @family.ai_keep_statement_files?
  end

  test "a member can't change it" do
    sign_in users(:family_member)

    patch settings_ai_features_url, params: { key: "chat", on: "0" }

    assert_redirected_to accounts_url
    assert @family.reload.ai_consented?(:chat)
  end
end
