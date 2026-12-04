require "test_helper"

class Settings::SchwabConnectionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)

    Setting.schwab_client_id = "app-key"
    Setting.schwab_client_secret = "app-secret"
  end

  teardown do
    Provider::Schwab::Connection.new.disconnect!
    Setting.schwab_client_id = nil
    Setting.schwab_client_secret = nil
  end

  test "connecting sends the administrator to Schwab with the registered callback" do
    with_self_hosting do
      get new_settings_schwab_connection_path

      assert_response :redirect
      location = URI.parse(response.location)
      query = Rack::Utils.parse_query(location.query)

      assert_equal "api.schwabapi.com", location.host
      assert_equal schwab_callback_url, query["redirect_uri"]
      assert_equal "app-key", query["client_id"]
      assert query["state"].present?
    end
  end

  test "connecting uses SCHWAB_REDIRECT_URI when set" do
    with_self_hosting do
      with_env_overrides("SCHWAB_REDIRECT_URI" => "https://sure.example.com/schwab_items/callback") do
        get new_settings_schwab_connection_path
      end

      query = Rack::Utils.parse_query(URI.parse(response.location).query)
      assert_equal "https://sure.example.com/schwab_items/callback", query["redirect_uri"]
    end
  end

  test "connecting without app credentials goes back to settings" do
    Setting.schwab_client_secret = nil

    with_self_hosting do
      get new_settings_schwab_connection_path

      assert_redirected_to settings_hosting_path
      assert_equal I18n.t("settings.schwab_connections.new.not_configured"), flash[:alert]
    end
  end

  test "the callback exchanges the code and stores the connection" do
    Provider::Schwab::Connection.any_instance.expects(:complete_authorization!)
      .with(code: "C0.abc@", redirect_uri: schwab_callback_url)

    with_self_hosting do
      state = start_connection

      get schwab_callback_path, params: { code: "C0.abc@", state: state }

      assert_redirected_to settings_hosting_path
      assert_equal I18n.t("settings.schwab_connections.callback.success"), flash[:notice]
    end
  end

  test "the callback rejects a state it did not issue" do
    Provider::Schwab::Connection.any_instance.expects(:complete_authorization!).never

    with_self_hosting do
      start_connection

      get schwab_callback_path, params: { code: "C0.abc@", state: "forged" }

      assert_redirected_to settings_hosting_path
      assert_equal I18n.t("settings.schwab_connections.callback.state_mismatch"), flash[:alert]
    end
  end

  test "a failed code exchange is logged and reported" do
    Provider::Schwab::Connection.any_instance.stubs(:complete_authorization!)
      .raises(Provider::Schwab::AuthorizationError, "Schwab rejected the token request (400): invalid_grant")

    with_self_hosting do
      state = start_connection

      assert_difference -> { DebugLogEntry.where(provider_key: "schwab").count }, 1 do
        get schwab_callback_path, params: { code: "C0.abc@", state: state }
      end

      assert_redirected_to settings_hosting_path
      assert_equal I18n.t("settings.schwab_connections.callback.failed"), flash[:alert]
    end
  end

  test "disconnecting clears the tokens" do
    Setting.schwab_refresh_token = "refresh"

    with_self_hosting do
      delete settings_schwab_connection_path

      assert_redirected_to settings_hosting_path
      assert_nil Setting.schwab_refresh_token
    end
  end

  test "only instance settings managers can connect" do
    sign_in users(:family_member)

    with_self_hosting do
      get new_settings_schwab_connection_path

      assert_redirected_to settings_hosting_path
      assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
    end
  end

  private
    def start_connection
      get new_settings_schwab_connection_path
      Rack::Utils.parse_query(URI.parse(response.location).query)["state"]
    end
end
