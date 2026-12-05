require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

# Missing translations do not raise in this app, so a wrong key would only
# show up as placeholder text in the page. Every zakat page is checked here.
class Zakat::TranslationsTest < ActionDispatch::IntegrationTest
  include ZakatTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    ZakatProfile.create!(user: @user, madhab: "hanafi", onboarded_at: Time.current)
    sign_in @user
  end

  test "no zakat page has a missing translation" do
    [ zakat_url, lens_zakat_url, rules_zakat_url, zakat_settings_url, zakat_settings_url(onboarding: true), zakat_metal_prices_url ].each do |url|
      get url

      if url == zakat_metal_prices_url
        assert_redirected_to zakat_settings_path
        follow_redirect!
      end

      assert_response :success, url
      assert_no_match(/translation[ _]missing/, response.body, url)
    end
  end
end
