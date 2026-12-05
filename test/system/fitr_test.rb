require "application_system_test_case"

class FitrTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(locale: "en", preferences: (@user.preferences || {}).merge(
      "preview_features_enabled" => true,
      "zakah_enabled" => false
    ))
    # Today's Hijri year per Umm al-Qura, or the next one once its Eid has passed.
    @hijri_year = Fitr::SeasonYear.new.upcoming
    @year_label = I18n.t("fitr.hijri_year", year: @hijri_year)
  end

  test "a household's Zakat al-Fitr from the Zakah nav to a completed season in History" do
    sign_in @user
    visit settings_preferences_path
    find("label[for='user_zakah_enabled']").click
    # The form auto-submits; wait for the save before leaving the page.
    wait_until { @user.reload.zakah_enabled? }

    visit root_path
    find("nav > ul > li > a[href='#{zakah_home_path}']", text: I18n.t("layouts.application.nav.zakah")).click
    within("[data-zakah-home-card=fitr]") { click_link I18n.t("zakah_home.show.fitr.open") }
    assert_selector "h1", text: I18n.t("fitr.seasons.current.title")

    # Region and currency
    click_fitr_nav "settings"
    within("[data-fitr-section=setting]") { click_link I18n.t("fitr.rates.index.setting.edit") }
    within("dialog[open]") do
      choose_option "region", "PS"
      choose_option "currency", "ILS"
      click_button I18n.t("fitr.settings.edit.save")
    end
    assert_text I18n.t("fitr.settings.update.saved")
    within("[data-fitr-section=setting]") { assert_text ApplicationController.helpers.fitr_region_label("PS") }

    # People
    click_fitr_nav "people"
    add_person "Amina", I18n.t("fitr.relationships.self")
    add_person "Yusuf", I18n.t("fitr.relationships.child")

    # A user-provided rate for this Hijri year
    click_fitr_nav "settings"
    within("[data-fitr-section=rates]") { click_link I18n.t("fitr.rates.index.rates.new") }
    within("dialog[open]") do
      assert_text I18n.t("fitr.user_provided")
      assert_equal @hijri_year.to_s, find_field(I18n.t("fitr.rates.form.hijri_year")).value
      fill_in I18n.t("fitr.rates.form.cash_per_person"), with: "10"
      click_button I18n.t("fitr.rates.form.save")
    end
    assert_text I18n.t("fitr.rates.create.created")

    # Start the season with everyone active ticked
    click_fitr_nav "overview"
    within("[data-fitr-start='#{@hijri_year}']") do
      @user.fitr_people.each { |person| assert_checked_field "fitr_season_person_#{person.id}" }
      click_button I18n.t("fitr.seasons.start.submit", year: @year_label)
    end
    assert_text I18n.t("fitr.seasons.create.created")
    within("[data-fitr-season='#{@hijri_year}']") { assert_selector "[data-fitr-status=draft]" }

    # Apply the rate, confirming it is user-provided
    within("[data-fitr-section=rate]") do
      find("input[type=radio][data-fitr-method=cash]").click
      click_button I18n.t("fitr.seasons.rate_form.review")
    end
    within("[data-fitr-section=review]") do
      assert_text I18n.t("fitr.user_provided")
      check I18n.t("fitr.seasons.review.confirm_unverified")
      click_button I18n.t("fitr.seasons.review.apply")
    end
    assert_text I18n.t("fitr.seasons.update.applied")
    within("[data-fitr-section=calculation]") do
      assert_selector "[data-fitr-breakdown]", text: "2 people × ₪10.00 = ₪20.00"
      assert_selector "[data-fitr-required] dd", text: "₪20.00"
    end
    assert_status :pending

    # A partial payment, then the rest
    add_payment "5"
    assert_status :partially_paid
    within("[data-fitr-section=payments]") { assert_selector "[data-fitr-remaining] dd", text: "₪15.00" }

    add_payment "15"
    assert_status :completed
    within("[data-fitr-section=payments]") { assert_selector "[data-fitr-remaining] dd", text: "₪0.00" }

    # History
    click_fitr_nav "history"
    within("[data-fitr-history-row='#{@hijri_year}']") do
      assert_selector "[data-fitr-status=completed]", text: I18n.t("fitr.statuses.completed")
      assert_text "₪20.00"
      assert_text I18n.t("fitr.origins.user_provided")
      click_link @year_label
    end
    assert_selector "h1", text: I18n.t("fitr.seasons.show.title", year: @year_label)
  end

  private
    def click_fitr_nav(key)
      within("nav[aria-label='#{I18n.t("fitr.nav.label")}']") { click_link I18n.t("fitr.nav.#{key}") }
      assert_selector "nav[aria-label='#{I18n.t("fitr.nav.label")}'] a[aria-current=page]", text: I18n.t("fitr.nav.#{key}")
    end

    # DS::Select is a button and a listbox, not a native <select>.
    def choose_option(method, value)
      trigger = find("##{method}_trigger")
      trigger.click
      trigger.ancestor("[data-controller~='select']").find("[role='option'][data-value='#{value}']").click
      assert_equal value, find("input[type=hidden][name='fitr_setting[#{method}]']", visible: :all).value
    end

    def add_person(name, relationship)
      click_link I18n.t("fitr.people.index.new"), match: :first
      within("dialog[open]") do
        fill_in I18n.t("fitr.people.form.name"), with: name
        select relationship, from: I18n.t("fitr.people.form.relationship")
        click_button I18n.t("fitr.people.form.save")
      end
      assert_text I18n.t("fitr.people.create.created")
      assert_selector "td", text: name
    end

    def add_payment(amount)
      within("[data-fitr-section=payments]") { click_link I18n.t("fitr.seasons.payments.new") }
      within("dialog[open]") do
        fill_in I18n.t("fitr.payments.form.amount"), with: amount
        click_button I18n.t("fitr.payments.form.save")
      end
      assert_text I18n.t("fitr.payments.create.created")
    end

    def assert_status(status)
      within("[data-fitr-season='#{@hijri_year}']") do
        assert_selector "[data-fitr-status=#{status}]", text: I18n.t("fitr.statuses.#{status}")
      end
    end
end
