require "application_system_test_case"

class Settings::HostingCredentialsTest < ApplicationSystemTestCase
  setup do
    user = users(:family_admin)
    user.update!(role: :super_admin)
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    Setting.llm_provider = "openai"
    Setting.openai_access_token = "original-key"
    sign_in user
    visit settings_hosting_path

    assert_field "setting_openai_access_token", with: "********"
  end

  teardown do
    Setting.openai_access_token = Setting.llm_provider = nil
  end

  test "autofill cannot submit credentials and saving one provider leaves other keys alone" do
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
  end

  test "auto-saving another setting keeps a draft key until its own form is saved" do
    high_res = Setting.brand_fetch_high_res_logos
    fill_in "setting_openai_access_token", with: "draft-key"
    find("label[for='setting_brand_fetch_high_res_logos']").click

    assert_text I18n.t("settings.hostings.update.success")
    assert_equal !high_res, Setting.brand_fetch_high_res_logos
    assert_field "setting_openai_access_token", with: "draft-key"
    assert_equal "original-key", Setting.openai_access_token

    within "[data-provider-settings-target=panel][data-provider=openai]" do
      click_button I18n.t("settings.hostings.save_credentials")
    end
    assert_field "setting_openai_access_token", with: "********"
    assert_equal "draft-key", Setting.openai_access_token
  end
end
