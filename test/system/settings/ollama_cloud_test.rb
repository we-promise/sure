require "application_system_test_case"

class Settings::OllamaCloudTest < ApplicationSystemTestCase
  test "autofill cannot submit credentials and saving one provider leaves other keys alone" do
    user = users(:family_admin)
    user.update!(role: :super_admin)
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    Provider::OllamaCloud.stubs(:available_models).returns(%w[gemma4:31b other:8b])
    Setting.llm_provider = "ollama_cloud"
    Setting.ollama_api_key = "original-key"
    sign_in user
    visit settings_hosting_path

    assert_select "setting_ollama_model", selected: "gemma4:31b"
    assert_field "setting_ollama_api_key", with: "********"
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
      for (const id of ["setting_ollama_api_key", "setting_realie_api_key", "setting_terrascoutx_api_key"]) {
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

    within "[data-provider-settings-target=panel][data-provider=ollama_cloud]" do
      fill_in "setting_ollama_api_key", with: "replacement-key"
      click_button I18n.t("settings.hostings.save_credentials")
    end
    assert_text I18n.t("settings.hostings.update.success")
    assert_equal "replacement-key", Setting.ollama_api_key
    assert_nil Setting.realie_api_key
    assert_nil Setting.terrascoutx_api_key

    select "other:8b", from: "setting_ollama_model"
    assert_selector "option[selected][value='other:8b']", visible: :all
    assert_equal "other:8b", Setting.ollama_model
  ensure
    Setting.ollama_model = Setting.ollama_api_key = Setting.llm_provider = nil
  end
end
