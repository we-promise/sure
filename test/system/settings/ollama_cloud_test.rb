require "application_system_test_case"

class Settings::OllamaCloudTest < ApplicationSystemTestCase
  test "moving focus across unchanged API keys does not resubmit the settings page" do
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

    # Simulate a password manager moving focus after a redirect. Observe the
    # submit events without navigating away, including the debounce interval.
    submissions = page.evaluate_async_script(<<~JS)
      const done = arguments[0];
      const submitted = [];
      const record = (event) => {
        event.preventDefault();
        submitted.push(event.target.querySelector("input[type=password]").name);
      };
      document.addEventListener("submit", record, true);
      for (const id of ["setting_ollama_api_key", "setting_terrascoutx_api_key"]) {
        const field = document.getElementById(id);
        field.focus();
        field.blur();
      }
      setTimeout(() => {
        document.removeEventListener("submit", record, true);
        done(submitted);
      }, 750);
    JS
    assert_empty submissions

    fill_in "setting_ollama_api_key", with: "replacement-key"
    find_field("setting_ollama_api_key").send_keys(:tab)
    assert_text I18n.t("settings.hostings.update.success")
    assert_equal "replacement-key", Setting.ollama_api_key

    select "other:8b", from: "setting_ollama_model"
    assert_selector "option[selected][value='other:8b']", visible: :all
    assert_equal "other:8b", Setting.ollama_model
  ensure
    Setting.ollama_model = Setting.ollama_api_key = Setting.llm_provider = nil
  end
end
