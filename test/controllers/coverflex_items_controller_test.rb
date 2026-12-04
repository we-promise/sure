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
end
