require "application_system_test_case"

# Forgery protection is off in the test environment, so these tests turn it on
# after signing in: the consent page must work with the CSRF check the
# Doorkeeper controllers now run.
class OauthConsentTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @verifier = SecureRandom.urlsafe_base64(48)
  end

  teardown do
    ActionController::Base.allow_forgery_protection = false
  end

  test "denying a third-party client sends access_denied to its redirect URI" do
    application = create_client(redirect_host: "localhost")

    sign_in @user
    ActionController::Base.allow_forgery_protection = true
    visit_consent_page(application)
    click_on I18n.t("doorkeeper.authorizations.buttons.deny")

    assert_redirected_to_client(application, error: "access_denied")
    assert_equal 0, Doorkeeper::AccessGrant.where(application: application).count
  end

  test "authorizing a third-party client sends a code to its redirect URI" do
    application = create_client(redirect_host: "localhost")

    sign_in @user
    ActionController::Base.allow_forgery_protection = true
    visit_consent_page(application)
    click_on I18n.t("doorkeeper.authorizations.buttons.authorize")

    assert_redirected_to_client(application, param: "code")
    assert_equal 1, Doorkeeper::AccessGrant.where(application: application, resource_owner_id: @user.id).count
  end

  private
    def server_port
      Capybara.current_session.server.port
    end

    # The health check needs no session and does not redirect, so the browser
    # stays on the client's callback URL with the query OAuth appended.
    def create_client(redirect_host:)
      visit rails_health_check_path

      Doorkeeper::Application.create!(
        name: "Example Client",
        redirect_uri: "http://#{redirect_host}:#{server_port}/up",
        scopes: "read",
        confidential: false
      )
    end

    def visit_consent_page(application)
      visit "/oauth/authorize?" + {
        client_id: application.uid,
        redirect_uri: application.redirect_uri,
        response_type: "code",
        scope: "read",
        state: "state-123",
        code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(@verifier), padding: false),
        code_challenge_method: "S256"
      }.to_query

      assert_text application.name
    end

    def assert_redirected_to_client(application, error: nil, param: nil)
      expected_prefix = application.redirect_uri
      wait_until { page.current_url.start_with?(expected_prefix) }
      assert page.current_url.start_with?(expected_prefix), "Expected a redirect to #{expected_prefix}, got #{page.current_url}"

      query = Rack::Utils.parse_query(URI.parse(page.current_url).query)
      assert_equal "state-123", query["state"]
      assert_equal error, query["error"] if error
      assert query[param].present?, "Expected #{param} in #{page.current_url}" if param
    end
end
