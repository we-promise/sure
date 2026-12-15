require "test_helper"

class Settings::PurchaseInboxesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:family_admin)
    @admin.update!(role: :super_admin, preferences: @admin.preferences.merge("preview_features_enabled" => true))
    sign_in @admin
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ApplicationController.any_instance.stubs(:redis_connected?).returns(true)
  end

  teardown do
    %i[purchase_inbox_enabled purchase_inbox_host purchase_inbox_username purchase_inbox_password
       purchase_inbox_authserv_id purchase_inbox_shop_domains].each { |field| Setting.public_send("#{field}=", nil) }
  end

  test "shows the mailbox settings, users' addresses and recently rejected emails" do
    Setting.purchase_inbox_username = "orders@example.com"
    DebugLogEntry.capture(category: "purchase_inbox", level: "info", message: "Order email rejected: unknown_sender",
                          source: "PurchasesMailbox", metadata: { reason: "unknown_sender", from: "spam@example.com", subject: "Win a prize" })

    get settings_purchase_inbox_url

    assert_response :success
    assert_includes response.body, "bob@bobdylan.com"
    assert_includes response.body, "orders+bob@example.com"
    assert_includes response.body, "spam@example.com"
    assert_includes response.body, "Win a prize"
  end

  test "an email too large to fetch is listed with its reason" do
    DebugLogEntry.capture(category: "purchase_inbox", level: "info", message: "Order email rejected: too_large",
                          source: "PurchasesMailbox", metadata: { reason: "too_large", size: 30.megabytes, from: "orders@shop.example", subject: "Invoice" })

    get settings_purchase_inbox_url

    assert_includes response.body, I18n.t("settings.purchase_inboxes.rejected.reasons.too_large")
  end

  test "an email for a deactivated user is listed with its reason" do
    DebugLogEntry.capture(category: "purchase_inbox", level: "info", message: "Order email rejected: inactive",
                          source: "PurchasesMailbox", metadata: { reason: "inactive", from: "former@example.com", subject: "Order 42" })

    get settings_purchase_inbox_url

    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.purchase_inboxes.rejected.reasons.inactive"))
  end

  test "never renders the stored password" do
    Setting.purchase_inbox_password = "s3cret-pass"

    get settings_purchase_inbox_url

    refute_includes response.body, "s3cret-pass"
  end

  test "is forbidden when not self-hosted" do
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)

    get settings_purchase_inbox_url

    assert_response :forbidden
  end

  test "needs preview features" do
    @admin.update!(preferences: @admin.preferences.merge("preview_features_enabled" => false))

    get settings_purchase_inbox_url

    assert_redirected_to root_path
  end

  test "a member who isn't an admin is turned away" do
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    sign_in member

    get settings_purchase_inbox_url

    assert_redirected_to settings_profile_path
  end

  test "a family admin who can't manage instance settings can't see the page" do
    @admin.update!(role: :admin)
    User.any_instance.stubs(:manages_instance_settings?).returns(false)
    DebugLogEntry.capture(category: "purchase_inbox", level: "info", message: "Order email rejected: unknown_sender",
                          source: "PurchasesMailbox", metadata: { reason: "unknown_sender", from: "other-family@example.com" })

    get settings_purchase_inbox_url

    assert_redirected_to settings_profile_path
  end

  test "update stores the connection and keeps the password when left blank" do
    patch settings_purchase_inbox_url, params: { setting: {
      host: "imap.example.com", port: "993", ssl: "1", username: "orders@example.com", password: "first",
      folder: "INBOX", processed_folder: "Sure/Done", shop_domains: "Amazon.com, allegro.pl", authserv_id: "MX.Google.com",
      require_sender_auth: "1"
    } }
    assert_redirected_to settings_purchase_inbox_url

    patch settings_purchase_inbox_url, params: { setting: { host: "imap.example.com", password: "" } }

    assert_equal "first", Setting.purchase_inbox_password
    assert_equal %w[amazon.com allegro.pl], Setting.purchase_inbox_shop_domains
    assert_equal "Sure/Done", Setting.purchase_inbox_processed_folder
    assert_equal "mx.google.com", Setting.purchase_inbox_authserv_id
  end

  test "the connection is saved all at once or not at all" do
    Setting.purchase_inbox_host = "imap.old.example"
    Setting.purchase_inbox_username = "old@example.com"
    Setting.stubs(:purchase_inbox_password=).raises(ActiveRecord::StatementInvalid, "write failed")

    assert_raises(ActiveRecord::StatementInvalid) do
      patch settings_purchase_inbox_url, params: { setting: { host: "imap.new.example", username: "new@example.com", password: "new" } }
    end
    Setting.unstub(:purchase_inbox_password=)

    assert_equal "imap.old.example", Setting.purchase_inbox_host
    assert_equal "old@example.com", Setting.purchase_inbox_username
  end

  test "a port outside 1 to 65535 is refused and nothing is saved" do
    Setting.purchase_inbox_port = 993

    [ "0", "65536", "99999", "imap" ].each do |port|
      patch settings_purchase_inbox_url, params: { setting: { host: "imap.changed.example", port: } }

      assert_redirected_to settings_purchase_inbox_url
      assert_equal I18n.t("settings.purchase_inboxes.update.invalid_port"), flash[:alert]
    end
    assert_equal 993, Setting.purchase_inbox_port
    assert_not_equal "imap.changed.example", Setting.purchase_inbox_host
  end

  test "automatic forwarding needs a login with a domain, since the plus address is built from it" do
    patch settings_purchase_inbox_url, params: { setting: { host: "imap.example.com", username: "orders", shop_domains: "amazon.com" } }

    assert_redirected_to settings_purchase_inbox_url
    assert_equal I18n.t("settings.purchase_inboxes.update.username_needs_domain"), flash[:alert]
    assert_nil Setting.purchase_inbox_username
    assert_nil Setting.purchase_inbox_host

    Setting.purchase_inbox_username = "orders"
    patch settings_purchase_inbox_url, params: { setting: { shop_domains: "amazon.com" } }
    assert_equal I18n.t("settings.purchase_inboxes.update.username_needs_domain"), flash[:alert]

    patch settings_purchase_inbox_url, params: { setting: { username: "orders", shop_domains: "" } }
    assert_equal I18n.t("settings.purchase_inboxes.update.saved"), flash[:notice]
    assert_equal "orders", Setting.purchase_inbox_username
  end

  test "can't be enabled without a trusted authentication host while authentication is required" do
    patch settings_purchase_inbox_url, params: { setting: {
      host: "imap.example.com", username: "orders@example.com", password: "x", authserv_id: "", require_sender_auth: "1", enabled: "1"
    } }

    assert_redirected_to settings_purchase_inbox_url
    assert_not Setting.purchase_inbox_enabled
    assert_equal I18n.t("settings.purchase_inboxes.update.incomplete"), flash[:alert]
  end

  test "clearing a required field while the mailbox is on turns it off and says so" do
    Setting.purchase_inbox_enabled = true
    Setting.purchase_inbox_host = "imap.example.com"
    Setting.purchase_inbox_username = "orders@example.com"
    Setting.purchase_inbox_password = "x"
    Setting.purchase_inbox_authserv_id = "mx.google.com"

    patch settings_purchase_inbox_url, params: { setting: { authserv_id: "" } }

    assert_not Setting.purchase_inbox_enabled
    assert_equal I18n.t("settings.purchase_inboxes.update.incomplete"), flash[:alert]
  end

  test "a family admin on an instance with several families can't change it" do
    @admin.update!(role: :admin)
    User.any_instance.stubs(:manages_instance_settings?).returns(false)

    patch settings_purchase_inbox_url, params: { setting: { host: "evil.example.com" } }

    assert_redirected_to settings_profile_path
    assert_nil Setting.purchase_inbox_host
  end

  test "the connection test says it uses the saved settings" do
    get settings_purchase_inbox_url

    assert_select "form[action='#{test_connection_settings_purchase_inbox_path}'] button", text: I18n.t("settings.purchase_inboxes.connection_form.test_connection")
    assert_includes response.body, I18n.t("settings.purchase_inboxes.connection_form.test_connection_hint")
  end

  test "test connection shows what the server answered" do
    PurchaseInbox::Poller.stubs(:test_connection).returns(ok: true, message_count: 3, authserv_ids: [ "mx.google.com" ], error: nil)

    post test_connection_settings_purchase_inbox_url

    assert_redirected_to settings_purchase_inbox_url
    assert_includes flash[:notice], "3"
    assert_includes flash[:notice], "mx.google.com"
  end

  test "test connection shows the error" do
    PurchaseInbox::Poller.stubs(:test_connection).returns(ok: false, message_count: nil, authserv_ids: [], error: "Invalid credentials")

    post test_connection_settings_purchase_inbox_url

    assert_includes flash[:alert], "Invalid credentials"
  end
end
