require "application_system_test_case"

class Settings::HostingCredentialsTest < ApplicationSystemTestCase
  test "autofill cannot submit credentials and saving one provider leaves other keys alone" do
    user = users(:family_admin)
    user.update!(role: :super_admin)
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    Setting.llm_provider = "openai"
    Setting.openai_access_token = "original-key"
    sign_in user
    visit settings_hosting_path

    assert_field "setting_openai_access_token", with: "********"
    assert_no_selector "form[data-controller~='auto-submit-form'] input[type=password]", visible: :all

    # Password managers may fill several fields and move focus after every redirect.
    submissions = page.evaluate_async_script(<<~JS)
      const done = arguments[0];
      const submitted = [];
      const record = (event) => {
        event.preventDefault();
        submitted.push(event.target.action);
      };
      document.addEventListener("submit", record, true);
      for (const id of ["setting_openai_access_token", "setting_realie_api_key", "setting_terrascoutx_api_key"]) {
        const field = document.getElementById(id);
        field.focus();
        field.value = "autofilled";
        field.dispatchEvent(new Event("input", { bubbles: true }));
        field.dispatchEvent(new Event("change", { bubbles: true }));
        field.blur();
      }
      setTimeout(() => {
        document.removeEventListener("submit", record, true);
        done(submitted);
      }, 750);
    JS
    assert_empty submissions

    within "[data-provider-settings-target=panel][data-provider=openai]" do
      fill_in "setting_openai_access_token", with: "replacement-key"
      click_button I18n.t("settings.hostings.save_credentials")
    end
    assert_text I18n.t("settings.hostings.update.success")
    assert_equal "replacement-key", Setting.openai_access_token
    assert_nil Setting.realie_api_key
    assert_nil Setting.terrascoutx_api_key
  ensure
    Setting.openai_access_token = Setting.llm_provider = nil
  end
end
