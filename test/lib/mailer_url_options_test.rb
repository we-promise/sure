require "test_helper"

class MailerUrlOptionsTest < ActiveSupport::TestCase
  SslConfig = Struct.new(:force_ssl, :assume_ssl)

  NO_SSL = SslConfig.new(false, false)

  test "uses https when the app forces SSL" do
    with_env_overrides(APP_DOMAIN: "sure.example.com", APP_PROTOCOL: nil) do
      assert_equal({ host: "sure.example.com", protocol: "https" }, MailerUrlOptions.build(SslConfig.new(true, false)))
    end
  end

  # A proxy terminating TLS in front of the app: the app sees plain HTTP and
  # is told to assume SSL, which does not reach mail sent from a job.
  test "uses https when the app assumes SSL" do
    with_env_overrides(APP_DOMAIN: "sure.example.com", APP_PROTOCOL: nil) do
      assert_equal "https", MailerUrlOptions.build(SslConfig.new(false, true))[:protocol]
    end
  end

  test "sets no protocol when the app is not served over SSL, so links stay http" do
    with_env_overrides(APP_DOMAIN: "sure.example.com", APP_PROTOCOL: nil) do
      assert_equal({ host: "sure.example.com" }, MailerUrlOptions.build(NO_SSL))
    end
  end

  # Tailscale Serve answers only on https, while both SSL settings stay off.
  test "APP_PROTOCOL sets the scheme whatever the SSL settings" do
    with_env_overrides(APP_DOMAIN: "sure.tailnet.ts.net", APP_PROTOCOL: "https") do
      assert_equal({ host: "sure.tailnet.ts.net", protocol: "https" }, MailerUrlOptions.build(NO_SSL))
    end
    with_env_overrides(APP_DOMAIN: "sure.lan", APP_PROTOCOL: "http") do
      assert_equal "http", MailerUrlOptions.build(SslConfig.new(true, true))[:protocol]
    end
  end

  test "reads APP_PROTOCOL as an operator may write it" do
    [ " HTTPS ", "https://" ].each do |value|
      with_env_overrides(APP_DOMAIN: "sure.example.com", APP_PROTOCOL: value) do
        assert_equal "https", MailerUrlOptions.build(NO_SSL)[:protocol], value.inspect
      end
    end
  end

  # Docker Compose passes a key listed as ${APP_PROTOCOL} but unset in .env
  # as an empty value.
  test "ignores an empty or unknown APP_PROTOCOL and falls back to the SSL settings" do
    [ "", "ftp", "htps" ].each do |value|
      with_env_overrides(APP_DOMAIN: "sure.example.com", APP_PROTOCOL: value) do
        assert_nil MailerUrlOptions.build(NO_SSL)[:protocol], value.inspect
        assert_equal "https", MailerUrlOptions.build(SslConfig.new(false, true))[:protocol], value.inspect
      end
    end
  end

  # The tests above check the options; these build a link with them the way a
  # mailer does, so they fail if Rails stops reading them the same way.
  test "links built with the options use the scheme they set" do
    with_env_overrides(APP_DOMAIN: "sure.example.com", APP_PROTOCOL: nil) do
      assert_equal "https://sure.example.com/password_reset/edit?token=abc",
        url_helpers.edit_password_reset_url(MailerUrlOptions.build(SslConfig.new(false, true)).merge(token: "abc"))
      assert_equal "http://sure.example.com/password_reset/edit?token=abc",
        url_helpers.edit_password_reset_url(MailerUrlOptions.build(NO_SSL).merge(token: "abc"))
    end
  end

  test "an APP_DOMAIN written as a full URL keeps its scheme when nothing else sets one" do
    with_env_overrides(APP_DOMAIN: "https://sure.example.com", APP_PROTOCOL: nil) do
      assert_equal "https://sure.example.com/", url_helpers.root_url(MailerUrlOptions.build(NO_SSL))
    end
  end

  # .env.example lists APP_DOMAIN with no value, which Compose passes as "".
  # Rails accepts that as a host and builds links like http:///password_reset.
  test "a blank APP_DOMAIN counts as missing instead of building links with no host" do
    with_env_overrides(APP_DOMAIN: "", APP_PROTOCOL: nil) do
      assert_raises(ArgumentError) { url_helpers.root_url(MailerUrlOptions.build(NO_SSL)) }
    end
  end

  test "production builds the mailer's link options with it" do
    assert_match(/^\s*config\.action_mailer\.default_url_options = MailerUrlOptions\.build\(config\)$/,
      Rails.root.join("config/environments/production.rb").read)
  end

  private
    def url_helpers
      Rails.application.routes.url_helpers
    end
end
