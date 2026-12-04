# frozen_string_literal: true

require "test_helper"

class CoverflexItemsControllerTest < ActionDispatch::IntegrationTest
  TURBO = { "ACCEPT" => "text/vnd.turbo-stream.html" }.freeze
  SESSION_BLOB = { token: "access", refresh_token: "refresh", user_agent_token: "device" }.to_json

  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
  end

  test "create stores only the session after a successful sign-in" do
    Provider::Coverflex.expects(:authenticate)
      .with(email: "person@example.com", password: "secret", otp: "123456", session_blob: nil)
      .returns(SESSION_BLOB)

    assert_difference "CoverflexItem.count", 1 do
      post coverflex_items_url, params: {
        coverflex_item: { email: "person@example.com", password: "secret", otp: "123456" }
      }
    end

    assert_redirected_to accounts_path
    item = @family.coverflex_items.order(:created_at).last
    assert_equal "person@example.com", item.email
    assert_equal SESSION_BLOB, item.session_blob
    refute_includes item.attributes.values.compact.map(&:to_s).join, "secret"
  end

  test "accounts page renders a coverflex connection" do
    @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)

    get accounts_url

    assert_response :success
    assert_includes response.body, I18n.t("providers.coverflex.name")
  end

  test "create asks for the SMS code without persisting or echoing the password" do
    Provider::Coverflex.expects(:authenticate).raises(Provider::Coverflex::OtpRequiredError)

    assert_no_difference "CoverflexItem.count" do
      post coverflex_items_url, params: {
        coverflex_item: { email: "person@example.com", password: "secret" }
      }, headers: TURBO
    end

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("coverflex_items.create.otp_required")
    assert_select "input[name='coverflex_item[email]'][value='person@example.com']"
    assert_select "input[name='coverflex_item[password]'][data-controller='coverflex-login'][data-coverflex-login-otp-required='true']"
    assert_not_includes response.body, "secret"
  end

  test "create reports rejected credentials" do
    Provider::Coverflex.expects(:authenticate).raises(Provider::Coverflex::AuthenticationError)

    assert_no_difference "CoverflexItem.count" do
      post coverflex_items_url, params: {
        coverflex_item: { email: "person@example.com", password: "wrong" }
      }, headers: TURBO
    end

    assert_includes response.body, I18n.t("coverflex_items.create.authentication_failed")
    assert_select "input[name='coverflex_item[password]'][data-coverflex-login-otp-required='true']", count: 0
  end

  test "create logs a failed trust request without credentials" do
    Provider::Coverflex.expects(:authenticate).raises(Provider::Coverflex::Error, "Coverflex trust request failed (HTTP 400)")

    assert_difference "DebugLogEntry.count", 1 do
      post coverflex_items_url, params: {
        coverflex_item: { email: "person@example.com", password: "secret", otp: "123456" }
      }, headers: TURBO
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "coverflex", entry.provider_key
    assert_equal "Coverflex trust request failed (HTTP 400)", entry.metadata["error_message"]
    refute_includes entry.metadata.to_json, "secret"
    refute_includes entry.metadata.to_json, "123456"
    assert_includes response.body, I18n.t("coverflex_items.create.connection_failed")
  end

  test "reconnect reuses the stored trusted device and clears requires_update" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB, status: :requires_update)
    renewed = { token: "new", refresh_token: "new-refresh", user_agent_token: "device" }.to_json
    Provider::Coverflex.expects(:authenticate)
      .with(email: "person@example.com", password: "secret", otp: nil, session_blob: SESSION_BLOB)
      .returns(renewed)

    patch coverflex_item_url(item), params: { coverflex_item: { name: "Coverflex", password: "secret" } }, headers: TURBO

    assert_response :success
    item.reload
    assert item.good?
    assert_equal renewed, item.session_blob
  end

  test "an SMS code without the password is rejected on update" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    Provider::Coverflex.expects(:authenticate).never

    patch coverflex_item_url(item), params: { coverflex_item: { name: "Coverflex", otp: "123456" } }, headers: TURBO

    assert_includes response.body, I18n.t("coverflex_items.update.password_required")
    assert_equal SESSION_BLOB, item.reload.session_blob
  end

  test "requests older history separately from sign-in and renders the history code field" do
    pending_blob = JSON.parse(SESSION_BLOB).merge(
      "history_challenge" => { action: "movement_history", operation_id: "operation-1", expires_at: 10.minutes.from_now.to_i }
    ).to_json
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: pending_blob)
    CoverflexItem.any_instance.expects(:request_history_authorization!)
    Provider::Coverflex.expects(:authenticate).never

    patch coverflex_item_url(item), params: { history_action: "request" }, headers: TURBO

    assert_response :success
    assert_includes response.body, I18n.t("coverflex_items.history.code_sent")
    assert_select "details[open]" do
      assert_select "summary form", count: 0
      assert_select "form form", count: 0
      assert_select "form input[name='coverflex_item[history_otp]']"
    end
    refute_includes response.body, "operation-1"
  end

  test "history action is available inside the connection details" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    CoverflexItem.any_instance.expects(:request_history_authorization!)
    CoverflexItem.any_instance.expects(:sync_later)

    patch coverflex_item_url(item), params: { history_action: "request" }, headers: TURBO

    assert_response :success
    assert_select "details[open]" do
      assert_select "summary form", count: 0
      assert_select "form input[name='history_action'][value='request']"
      assert_select "form button", text: I18n.t("settings.providers.coverflex_panel.load_history")
    end
  end

  test "history verification schedules a backfill without echoing the code" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    CoverflexItem.any_instance.expects(:verify_history_otp!).with("123456")
    CoverflexItem.any_instance.expects(:sync_later)

    patch coverflex_item_url(item), params: { history_action: "verify", coverflex_item: { history_otp: "123456" } }, headers: TURBO

    assert_response :success
    assert_includes response.body, I18n.t("coverflex_items.history.sync_started")
    refute_includes response.body, "123456"
  end

  test "history actions cannot access another family's connection" do
    item = families(:empty).coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    CoverflexItem.any_instance.expects(:request_history_authorization!).never

    patch coverflex_item_url(item), params: { history_action: "request" }, headers: TURBO

    assert_response :not_found
  end

  test "history authorization waits for an in-progress sync" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    item.syncs.create!
    CoverflexItem.any_instance.expects(:request_history_authorization!).never

    patch coverflex_item_url(item), params: { history_action: "request" }, headers: TURBO

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("coverflex_items.history.sync_in_progress")
  end

  test "non-admins cannot request history verification" do
    sign_in users(:family_member)
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    CoverflexItem.any_instance.expects(:request_history_authorization!).never

    patch coverflex_item_url(item), params: { history_action: "request" }, headers: TURBO

    assert_response :forbidden
  end

  test "repeating a login without the pending code does not send another SMS" do
    Provider::Coverflex.expects(:authenticate).once.raises(Provider::Coverflex::OtpRequiredError)
    attributes = { email: "person@example.com", password: "secret" }

    2.times do
      post coverflex_items_url, params: { coverflex_item: attributes }, headers: TURBO
      assert_response :unprocessable_entity
      assert_includes response.body, I18n.t("coverflex_items.create.otp_required")
    end
  end

  test "switching the connection email does not send another user's trusted device token" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    Provider::Coverflex.expects(:authenticate)
      .with(email: "other@example.com", password: "secret", otp: nil, session_blob: nil)
      .returns(SESSION_BLOB)

    patch coverflex_item_url(item), params: { coverflex_item: { name: "Coverflex", email: "other@example.com", password: "secret" } }, headers: TURBO

    assert_response :success
    assert_equal "other@example.com", item.reload.email
  end
end
