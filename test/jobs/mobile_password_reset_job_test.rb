require "test_helper"

class MobilePasswordResetJobTest < ActiveJob::TestCase
  include ActionMailer::TestHelper

  test "emails a user with a local password" do
    user = users(:family_admin)

    assert_enqueued_email_with PasswordMailer, :mobile_password_reset, params: { user: user } do
      MobilePasswordResetJob.perform_now(user.email)
    end
  end

  test "sends nothing for unknown and SSO-only users" do
    assert_no_enqueued_emails do
      [ "nobody@example.com", "", users(:sso_only).email ].each do |email|
        MobilePasswordResetJob.perform_now(email)
      end
    end
  end

  test "sends nothing when password features are disabled" do
    AuthConfig.stubs(:password_features_enabled?).returns(false)

    assert_no_enqueued_emails do
      MobilePasswordResetJob.perform_now(users(:family_admin).email)
    end
  end
end
