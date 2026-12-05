require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

class Zakat::PricesTest < ActionDispatch::IntegrationTest
  include ZakatTestHelper
  include ActiveJob::TestHelper

  GUARD_KEYS = [ ZakatMetalPricesSyncJob::LIVE_FRESH_KEY, "zakat:metal_prices:live_requested", "zakat:metal_prices:backfill:USD" ].freeze

  setup do
    clear_guards
    ZakatMetalPrice.provider.delete_all
    @user = zakat_user
    @user.update!(password: user_password_test, password_confirmation: user_password_test, onboarded_at: Time.current)
    @user.family.start_trial_subscription! # managed mode (SELF_HOSTED unset) needs a trial or subscription
    ZakatProfile.create!(user: @user, madhab: "contemporary", onboarded_at: Time.current)
    sign_in @user
  end

  teardown { clear_guards }

  test "Refresh prices queues one live refresh, then throttles" do
    assert_enqueued_with(job: ZakatMetalPricesSyncJob, args: [ { live: true } ]) do
      post refresh_zakat_metal_prices_url
    end
    assert_redirected_to zakat_url
    assert_equal I18n.t("zakat.metal_prices.refresh.queued"), flash[:notice]

    assert_no_enqueued_jobs(only: ZakatMetalPricesSyncJob) { post refresh_zakat_metal_prices_url }
    assert_equal I18n.t("zakat.metal_prices.refresh.fresh"), flash[:notice]
  end

  test "Refresh prices needs preview features like every zakat page" do
    @user.update!(preferences: { "preview_features_enabled" => false })

    assert_no_enqueued_jobs { post refresh_zakat_metal_prices_url }
  end

  test "with no price the page says calculation pending, never a zero amount, and asks for prices once" do
    zakat_cash_account(@user, balances: { 2.years.ago.to_date => 10_000 })

    assert_enqueued_jobs 1, only: ZakatMetalPricesSyncJob do
      get zakat_url
      get zakat_url
    end

    assert_response :success
    assert_select "p", text: I18n.t("zakat.hero.pending")
    assert_select "#zakat-prices", text: /#{Regexp.escape(I18n.t("zakat.prices.missing"))}/
    assert_no_match(/translation[ _]missing/, response.body)
  end

  test "the prices section shows both metals, the applied nisab and the source" do
    zakat_cash_account(@user, balances: { 2.years.ago.to_date => 25_500 })
    zakat_prices(@user, gold: 100, silver: 1, on: 3.years.ago.to_date)

    get zakat_url

    assert_select "#zakat-prices" do
      assert_select "*", text: /Gold per gram/
      assert_select "*", text: /Silver per gram/
      assert_select "*", text: I18n.t("zakat.prices.kinds.manual")
      assert_select "*", text: /\$8,500\.00/                      # 85 g x 100 (gold, applied)
      assert_select "*", text: /\$595\.00/                        # 595 g x 1 (silver)
    end
    assert_select "*", text: I18n.t("zakat.hero.nisab_ratio", percent: "300")  # 25,500 / 8,500, not capped at 100
    assert_select "*", text: I18n.t("zakat.hero.nisab_multiple", multiple: "3")
    assert_select "[role=progressbar][aria-label=?]", I18n.t("zakat.hero.hawl_progress")
  end

  private
    def clear_guards
      Sidekiq.redis { |conn| conn.call("DEL", *GUARD_KEYS) }
    end
end
