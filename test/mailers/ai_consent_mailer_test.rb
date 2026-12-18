require "test_helper"

class AiConsentMailerTest < ActionMailer::TestCase
  test "tells a member which background features were turned on and what each sends, in their language" do
    member = users(:family_member)
    member.update!(locale: "en")

    mail = AiConsentMailer.with(user: member, keys: %i[categorize], by: users(:family_admin)).background_turned_on

    assert_equal [ member.email ], mail.to
    body = mail.text_part.body.to_s
    assert_includes body, users(:family_admin).display_name
    assert_includes body, I18n.t("ai.consent_rows.categorize")
    assert_includes body, I18n.t("ai.sends.transaction_notes")
    assert_includes body, "/settings/preferences#ai"
  end

  test "is written in the member's language, not that of the admin who saved" do
    I18n.backend.store_translations(:fr, ai_consent_mailer: { background_turned_on: { subject: "Sujet" } })
    member = users(:family_member)
    member.update!(locale: "fr")

    assert_equal "Sujet", AiConsentMailer.with(user: member, keys: %i[detect_merchants], by: nil).background_turned_on.subject
  ensure
    I18n.backend.reload!
  end
end
