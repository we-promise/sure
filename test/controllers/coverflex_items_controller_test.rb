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
    assert_includes response.body, I18n.t("coverflex_items.coverflex_item.status_never")
    assert_includes response.body, I18n.t("coverflex_items.coverflex_item.delete")
  end

  test "setup empty state distinguishes no wallet from a linked wallet" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    CoverflexItem::AccountFlow.any_instance.stubs(:import_accounts_with_user_facing_error).returns(nil)
    CoverflexItem::AccountFlow.any_instance.stubs(:unlinked_provider_accounts).returns([])

    get setup_accounts_coverflex_item_url(item)
    assert_response :success
    assert_includes response.body, I18n.t("coverflex_items.setup_accounts.no_wallet_found")
    refute_includes response.body, I18n.t("coverflex_items.setup_accounts.all_accounts_linked")

    provider_account = item.coverflex_accounts.create!(account_id: "meal-pocket", name: "Meals", currency: "EUR")
    account = Account.create!(
      family: @family, name: "Meals", accountable: Depository.new(subtype: "checking"),
      balance: 0, currency: "EUR"
    )
    AccountProvider.create!(account: account, provider: provider_account)

    get setup_accounts_coverflex_item_url(item)
    assert_response :success
    assert_includes response.body, I18n.t("coverflex_items.setup_accounts.all_accounts_linked")
  end

  test "Coverflex error and setup dialogs render their localized labels" do
    error_html = ApplicationController.render(
      partial: "coverflex_items/api_error",
      locals: { error_message: "Request failed", return_path: accounts_path }
    )
    setup_html = ApplicationController.render(partial: "coverflex_items/setup_required", locals: { provider_key: "coverflex" })

    assert_includes error_html, I18n.t("coverflex_items.api_error.invalid_api_key_label")
    assert_includes error_html, I18n.t("coverflex_items.api_error.check_provider_settings")
    assert_includes setup_html, I18n.t("coverflex_items.setup_required.title")
    refute_match(/Translation missing/, error_html + setup_html)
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

  test "create stops after reporting missing credentials" do
    Provider::Coverflex.expects(:authenticate).never

    assert_no_difference "CoverflexItem.count" do
      post coverflex_items_url, params: { coverflex_item: { email: "person@example.com" } }, headers: TURBO
    end

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("coverflex_items.create.credentials_required")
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

  test "reconnect keeps the challenged connection open without echoing its password" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    other = @family.coverflex_items.create!(name: "Other", email: "other@example.com", session_blob: SESSION_BLOB)
    Provider::Coverflex.expects(:authenticate).raises(Provider::Coverflex::OtpRequiredError)

    patch coverflex_item_url(item), params: {
      coverflex_item: { name: "Coverflex", email: "new@example.com", password: "secret" }
    }, headers: TURBO

    assert_response :unprocessable_entity
    assert_select "details[open]" do
      assert_select "input[name='coverflex_item[email]'][value='new@example.com']"
      assert_select "input[name='coverflex_item[password]'][data-coverflex-login-form='#{item.id}'][data-coverflex-login-otp-required='true']"
    end
    assert_select "input[name='coverflex_item[password]'][data-coverflex-login-form='#{other.id}'][data-coverflex-login-otp-required='true']", count: 0
    assert_select "input[name='coverflex_item[password]'][data-coverflex-login-form='new'][data-coverflex-login-otp-required='true']", count: 0
    assert_not_includes response.body, "secret"
  end

  test "reconnect preserves the edited email after authentication or provider errors" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    other = @family.coverflex_items.create!(name: "Other", email: "other@example.com", session_blob: SESSION_BLOB)

    [ Provider::Coverflex::AuthenticationError, Provider::Coverflex::TransientError ].each do |error|
      Provider::Coverflex.expects(:authenticate).raises(error)

      patch coverflex_item_url(item), params: {
        coverflex_item: { name: "Coverflex", email: "changed@example.com", password: "secret", otp: "123456" }
      }, headers: TURBO

      assert_response :unprocessable_entity
      assert_select "details[open]" do
        assert_select "input[name='coverflex_item[email]'][value='changed@example.com']"
        assert_select "input[name='coverflex_item[password]'][data-coverflex-login-otp-required='false']"
      end
      assert_select "input[name='coverflex_item[email]'][value='other@example.com']"
      assert_not_includes response.body, "secret"
      assert_not_includes response.body, "123456"
      assert_equal "person@example.com", item.reload.email
      assert_equal "other@example.com", other.reload.email
    end
  end

  test "reconnect preserves the edited email when the password is missing" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    Provider::Coverflex.expects(:authenticate).never

    patch coverflex_item_url(item), params: {
      coverflex_item: { name: "Coverflex", email: "changed@example.com" }
    }, headers: TURBO

    assert_response :unprocessable_entity
    assert_select "details[open] input[name='coverflex_item[email]'][value='changed@example.com']"
    assert_equal "person@example.com", item.reload.email
  end

  test "reconnect asks the user to retry while a sync is pending" do
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: SESSION_BLOB)
    item.syncs.create!
    Provider::Coverflex.expects(:authenticate).never

    patch coverflex_item_url(item), params: { coverflex_item: { name: "Coverflex", password: "secret" } }, headers: TURBO

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("coverflex_items.update.sync_in_progress")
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

  test "a rejected history code returns the form to request a replacement" do
    pending_blob = JSON.parse(SESSION_BLOB).merge(
      "history_challenge" => { action: "movement_history", operation_id: "operation-1", expires_at: 10.minutes.from_now.to_i }
    ).to_json
    item = @family.coverflex_items.create!(name: "Coverflex", email: "person@example.com", session_blob: pending_blob)
    Provider::Coverflex.any_instance.expects(:request)
      .with(:post, "/sessions/renew", token: "refresh", body: {})
      .returns(stub(code: "200", body: { token: "new-access", refresh_token: "new-refresh" }.to_json))
    Provider::Coverflex.any_instance.expects(:request)
      .with(:post, "/sca/authenticate", token: "new-access",
        body: { action: "movement_history", operation_id: "operation-1", otp: "wrong-code" })
      .returns(stub(code: "400"))

    patch coverflex_item_url(item), params: {
      history_action: "verify",
      coverflex_item: { history_otp: "wrong-code" }
    }, headers: TURBO

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("coverflex_items.history.invalid_code")
    assert_select "input[name='history_action'][value='request']"
    assert_select "button[type='submit']", text: I18n.t("settings.providers.coverflex_panel.load_history")
    assert_not JSON.parse(item.reload.session_blob).key?("history_challenge")
    assert_equal "new-refresh", JSON.parse(item.session_blob)["refresh_token"]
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

class CoverflexReconnectConcurrencyTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  class BlockingProvider
    def initialize(started, resume, fail_renewal:)
      @started = started
      @resume = resume
      @fail_renewal = fail_renewal
    end

    def refresh_session!
      @started << true
      @resume.pop
      raise Provider::Coverflex::AuthenticationError, "old session expired" if @fail_renewal

      session_blob
    end

    def session_blob
      { token: "old-rotated", refresh_token: "old-rotated-refresh" }.to_json
    end

    def get_pockets
      []
    end

    def history_authorized?
      false
    end
  end

  setup do
    sign_in users(:family_admin)
    @item = families(:dylan_family).coverflex_items.create!(
      name: "Coverflex", email: "old@example.com",
      session_blob: { token: "old", refresh_token: "old-refresh" }.to_json
    )
  end

  teardown do
    if @item&.persisted?
      @item.syncs.delete_all
      @item.destroy!
    end
  end

  test "reconnect cannot race a successful renewal" do
    assert_reconnect_waits_for_renewal(fail_renewal: false)
  end

  test "reconnect cannot be invalidated by an old failed renewal" do
    assert_reconnect_waits_for_renewal(fail_renewal: true)
  end

  private

    def assert_reconnect_waits_for_renewal(fail_renewal:)
      started = Queue.new
      resume = Queue.new
      provider = BlockingProvider.new(started, resume, fail_renewal: fail_renewal)
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          CoverflexItem::Importer.new(CoverflexItem.find(@item.id), provider: provider).import
        end
      rescue Provider::Coverflex::AuthenticationError
        :expired
      end
      Timeout.timeout(10) { started.pop }

      renewed = { token: "new", refresh_token: "new-refresh", user_agent_token: "device" }.to_json
      Provider::Coverflex.expects(:authenticate).once.returns(renewed)
      Timeout.timeout(10) do
        patch coverflex_item_url(@item), params: {
          coverflex_item: { name: "Coverflex", email: "new@example.com", password: "secret" }
        }, headers: CoverflexItemsControllerTest::TURBO
      end
      assert_response :unprocessable_entity
      assert_includes response.body, I18n.t("coverflex_items.update.sync_in_progress")

      resume << true
      result = worker.value
      if fail_renewal
        assert_equal :expired, result
      else
        assert result[:success]
      end
      patch coverflex_item_url(@item), params: {
        coverflex_item: { name: "Coverflex", email: "new@example.com", password: "secret" }
      }, headers: CoverflexItemsControllerTest::TURBO

      assert_response :success
      assert_equal "new@example.com", @item.reload.email
      assert_equal renewed, @item.session_blob
      assert @item.good?
    ensure
      resume << true if worker&.alive?
      worker&.join(10)
    end
end
