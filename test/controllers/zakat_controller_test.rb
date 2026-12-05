require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

class ZakatControllerTest < ActionDispatch::IntegrationTest
  include ZakatTestHelper

  # The fixture user has finished onboarding and has a subscription, so the
  # app's own gates let the request through; their accounts come from fixtures.
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    zakat_prices(@user, gold: 100, silver: 1)
    zakat_cash_account(@user, balances: { 400.days.ago.to_date => 20_000 }, name: "Zakat savings")
    sign_in @user
  end

  test "sends a new user to set up their madhab first" do
    get zakat_url

    assert_redirected_to zakat_settings_url(onboarding: true)
  end

  test "shows the amount due with its receipt" do
    ZakatProfile.create!(user: @user, madhab: "contemporary", onboarded_at: Time.current)

    get zakat_url

    assert_response :success
    assert_select "[role=progressbar]"
    assert_select "#zakat-receipt"
    assert_match "Zakat savings", response.body
  end

  test "is English only: ?lang=ar is ignored and nothing is mirrored" do
    ZakatProfile.create!(user: @user, madhab: "hanafi", onboarded_at: Time.current)

    get zakat_url(lang: "ar")

    assert_response :success
    assert_select "[dir=rtl]", 0
    assert_select "link[href*='zakat_glass']", 0
    assert_no_match(/[؀-ۿ]/, response.body.gsub(%r{<script.*?</script>}m, ""))
    assert_match "Zakat", response.body
  end

  test "an existing user with the backfilled default sees the page with a default notice" do
    ZakatProfile.create!(user: @user, madhab: "contemporary", madhab_source: "existing_user_default")

    get zakat_url

    assert_response :success
    assert_match "Default profile", response.body
  end

  test "rules page renders and the madhab lens page is gone" do
    ZakatProfile.create!(user: @user, madhab: "maliki", onboarded_at: Time.current)

    assert_not respond_to?(:lens_zakat_url)
    get "/zakat/lens"
    assert_response :not_found

    get rules_zakat_url
    assert_response :success
    assert_select "#rule-HAWL-HNF"
  end

  test "json shows the same result" do
    ZakatProfile.create!(user: @user, madhab: "contemporary", onboarded_at: Time.current)

    get zakat_url(format: :json)

    assert_response :success
    body = response.parsed_body
    assert_includes %w[due paid hawl_in_progress below_nisab], body["status"]
    assert body["line_items"].any? { |line| line["account_name"] == "Zakat savings" }
    assert body.key?("in_kind")
  end

  test "hidden from users who did not opt in to preview features" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get zakat_url

    assert_redirected_to root_url
  end
end
