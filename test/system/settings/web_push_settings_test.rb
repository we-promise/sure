require "application_system_test_case"
require Rails.root.join("test/support/web_push_test_helper")

class Settings::WebPushSettingsTest < ApplicationSystemTestCase
  include WebPushTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(role: :super_admin)
    enable_web_push_preview(@user)
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    @saved_env = %w[WEB_PUSH_VAPID_PUBLIC_KEY WEB_PUSH_VAPID_PRIVATE_KEY WEB_PUSH_VAPID_SUBJECT].index_with do |key|
      ENV.delete(key)
    end
    reset_web_push_settings
    sign_in @user
  end

  teardown do
    reset_web_push_settings
    @saved_env.each { |key, value| ENV[key] = value unless value.nil? }
  end

  test "generate keys, edit subject without confirmation, confirm manual key replacement, and enable device" do
    visit settings_hosting_path

    click_on I18n.t("settings.hostings.web_push_settings.generate_button")
    assert_button I18n.t("settings.hostings.web_push_settings.regenerate_button")
    original_public = Setting.web_push_vapid_public_key
    original_private = Setting.web_push_vapid_private_key
    assert WebPush::Client.configured?

    # Editing only the contact URI saves immediately without a rotation prompt.
    fill_in I18n.t("settings.hostings.web_push_settings.subject_label"), with: "mailto:ops@example.test"
    click_on I18n.t("settings.hostings.web_push_settings.save_keys")
    assert_no_selector "dialog#confirm-dialog[open]"
    assert_rendered_setting :web_push_vapid_subject, "mailto:ops@example.test"
    assert_equal "mailto:ops@example.test", Setting.web_push_vapid_subject

    # An invalid contact URI is rejected with an inline alert and preserved input.
    fill_in I18n.t("settings.hostings.web_push_settings.subject_label"), with: "ops@example.test"
    click_on I18n.t("settings.hostings.web_push_settings.save_keys")
    assert_text I18n.t("settings.hostings.update.web_push_subject_invalid")
    assert_equal "ops@example.test", find_field(I18n.t("settings.hostings.web_push_settings.subject_label")).value
    assert_equal "mailto:ops@example.test", Setting.web_push_vapid_subject

    # Replacing the stored key pair via manual paste opens the rotation confirmation.
    replacement = WebPush.generate_key
    fill_in I18n.t("settings.hostings.web_push_settings.public_key_label"), with: replacement.public_key
    fill_in I18n.t("settings.hostings.web_push_settings.private_key_label"), with: replacement.private_key
    fill_in I18n.t("settings.hostings.web_push_settings.subject_label"), with: "mailto:ops@example.test"
    click_on I18n.t("settings.hostings.web_push_settings.save_keys")

    assert_selector "dialog#confirm-dialog[open]"
    assert_text I18n.t("settings.hostings.web_push_settings.confirm_regenerate.title")
    find("dialog#confirm-dialog button[value='cancel']").click
    assert_no_selector "dialog#confirm-dialog[open]"
    assert_equal original_public, Setting.web_push_vapid_public_key
    assert_equal original_private, Setting.web_push_vapid_private_key

    # Confirming the dialog persists the replacement key pair.
    click_on I18n.t("settings.hostings.web_push_settings.save_keys")
    assert_selector "dialog#confirm-dialog[open]"
    within("dialog#confirm-dialog") { click_on I18n.t("settings.hostings.web_push_settings.replace_button") }
    assert_rendered_setting :web_push_vapid_public_key, replacement.public_key
    assert_equal replacement.public_key, Setting.web_push_vapid_public_key
    assert_equal replacement.private_key, Setting.web_push_vapid_private_key
    assert WebPush::Client.configured?

    # Preferences now exposes the stored public key so the browser can enable push.
    visit settings_preferences_path
    assert_selector "[data-controller='web-push'][data-web-push-public-key-value='#{replacement.public_key}']"
  end

  private
    # The success notice removes itself after a few seconds, so wait for the
    # stored value the form carries once the page has rendered after the save.
    def assert_rendered_setting(key, value)
      assert_selector "input[name='setting[#{key}_rendered]'][value='#{value}']", visible: :hidden
    end

    def reset_web_push_settings
      %i[web_push_vapid_public_key web_push_vapid_private_key web_push_vapid_subject].each do |key|
        Setting.public_send("#{key}=", nil)
      end
    end
end
