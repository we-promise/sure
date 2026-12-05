require "application_system_test_case"

class ZakahTest < ApplicationSystemTestCase
  STEPS = %w[assets total debts nisab hawl result].freeze

  setup do
    @user = users(:family_admin)
    @user.update!(locale: "en", preferences: (@user.preferences || {}).merge(
      "preview_features_enabled" => true,
      "zakah_enabled" => false
    ))
    # The page reads stored rates only; Zakah::PriceHistoryImportJob downloads what is missing.
    ExchangeRate.expects(:find_or_fetch_rate).never
  end

  test "a preview user turns Zakah on in preferences and opens it from the nav" do
    sign_in @user
    visit settings_preferences_path

    find("label[for='user_zakah_enabled']").click
    # The form auto-submits; wait for the save before leaving the page.
    wait_until { @user.reload.zakah_enabled? }
    assert @user.zakah_enabled?

    visit root_path
    nav_link = find("nav > ul > li:has(> a[href='#{portfolio_path}']) + li > a[href='#{zakah_home_path}']",
                    text: I18n.t("layouts.application.nav.zakah"))
    nav_link.click
    within("[data-zakah-home-card=mal]") { click_link I18n.t("zakah_home.show.mal.open") }

    assert_selector "h1", text: I18n.t("zakah.show.title")
    assert_equal STEPS, rendered_steps
    within("[data-zakah-step=result]") { assert_text I18n.t("zakah.estimate_incomplete") }
  end

  # Hawl, NetWealth and Nisab are stubs that only return gaps, so these stand
  # in for them (#8, #9); replace with real account data once they are built.
  # The Capybara server runs in this process, so any_instance stubs reach it.
  test "the result step shows the amount due, below nisab, or when the hawl completes" do
    enable_zakah
    sign_in @user

    anniversary = 10.days.ago.to_date
    stub_interfaces(complete: true, anniversary_on: anniversary, net: 20_000, nisab: 5_950)
    visit zakah_path
    within("[data-zakah-step=result]") do
      assert_text "$500.00"
      assert_text I18n.t("zakah.result.valued_on", date: I18n.l(anniversary, format: :long))
    end

    stub_interfaces(complete: true, anniversary_on: anniversary, net: 5_000, nisab: 5_950)
    visit zakah_path
    within("[data-zakah-step=result]") { assert_text I18n.t("zakah.result.below_nisab") }

    pending_on = 20.days.from_now.to_date
    stub_interfaces(complete: false, anniversary_on: pending_on, net: 20_000, nisab: 5_950)
    visit zakah_path
    within("[data-zakah-step=result]") do
      assert_text I18n.t("zakah.result.hawl_pending", date: I18n.l(pending_on, format: :long))
      assert_no_text "$"
    end
  end

  test "each feature form opens in the modal from its step" do
    enable_zakah
    sign_in @user
    visit zakah_path

    [
      [ "assets", "zakah.assets.open_form", "zakah.accounts.edit.title" ],
      [ "debts", "zakah.debts.open_form", "zakah.debts.edit.title" ],
      [ "hawl", "zakah.hawl.open_form", "zakah.hawl.edit.title" ]
    ].each do |step, link_key, title_key|
      within("[data-zakah-step=#{step}]") { click_link I18n.t(link_key) }

      within("dialog[open]") do
        assert_text I18n.t(title_key)
        click_button I18n.t("shared.cancel")
      end
      assert_no_selector "dialog[open]"
    end
  end

  private
    def enable_zakah
      @user.update!(preferences: @user.preferences.merge("zakah_enabled" => true))
    end

    def rendered_steps
      assert_selector "[data-zakah-step]", count: STEPS.size
      all("[data-zakah-step]").map { |step| step["data-zakah-step"] }
    end

    def stub_interfaces(complete:, anniversary_on:, net:, nisab:)
      zero = Money.new(0, "USD")
      Zakah::Hawl.any_instance.stubs(:status).returns(
        Zakah::Hawl::Status.new(found_start_on: anniversary_on - 354, confirmed_start_on: anniversary_on - 354,
                                anniversary_on: anniversary_on, complete: complete, gaps: [])
      )
      Zakah::NetWealth.any_instance.stubs(:on).returns(
        Zakah::NetWealth::Breakdown.new(lines: [], zakatable_total: Money.new(net, "USD"),
                                        eligible_debt: zero, surplus_assets: zero,
                                        earned_interest: zero, interest_owed: zero, gaps: [])
      )
      Zakah::Nisab.any_instance.stubs(:on).returns(
        Zakah::Nisab::Value.new(threshold: Money.new(nisab, "USD"), basis: :silver,
                                gold: Money.new(nisab * 2, "USD"), silver: Money.new(nisab, "USD"),
                                gold_quote_on: Date.current, silver_quote_on: Date.current, gaps: [])
      )
    end
end
