require "test_helper"

class PasswordMailerTest < ActionMailer::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "password_reset links to the web form" do
    assert_reset_email PasswordMailer.with(user: @user).password_reset, path: "/password_reset/edit"
  end

  test "mobile_password_reset sends the same email with a link that opens the app" do
    assert_reset_email PasswordMailer.with(user: @user).mobile_password_reset, path: "/password_reset/mobile_redirect"
  end

  private
    def assert_reset_email(email, path:)
      assert_equal [ @user.email ], email.to
      assert_equal I18n.t("password_mailer.password_reset.subject", product_name: Rails.configuration.x.product_name), email.subject

      body = Nokogiri::HTML(email.body.decoded)
      assert_includes body.text, I18n.t("password_mailer.password_reset.ignore_if_not_requested")

      link = URI.parse(body.at_css("a")["href"])
      assert_equal path, link.path
      token = Rack::Utils.parse_query(link.query).fetch("token")
      assert_equal @user, User.find_by_token_for(:password_reset, token)
    end
end
