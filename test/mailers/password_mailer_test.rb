require "test_helper"

class PasswordMailerTest < ActionMailer::TestCase
  test "the reset link carries a token that finds the user" do
    user = users(:family_admin)
    mail = PasswordMailer.with(user: user).password_reset

    link = Nokogiri::HTML(mail.body.to_s).at_css("a[href*='password_reset/edit']")["href"]
    token = Rack::Utils.parse_query(URI(link).query).fetch("token")

    assert_equal user, User.find_by_token_for(:password_reset, token)
  end
end
