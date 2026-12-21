require "application_system_test_case"

class SettingsTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)

    # Base settings available to all users
    @settings_links = [
      [ "Accounts", accounts_path ]
    ]

    @settings_links << [ "Bank sync", settings_providers_path ] if @user.admin?

    @settings_links += [
      [ "Preferences", settings_preferences_path ],
      [ "Profile Info", settings_profile_path ],
      [ "Security", settings_security_path ],
      [ "Categories", categories_path ],
      [ "Tags", tags_path ],
      [ "Rules", rules_path ],
      [ "Merchants", family_merchants_path ],
      [ "Guides", settings_guides_path ],
      [ "What's new", changelog_path ],
      [ "Feedback", feedback_path ]
    ]

    # Add admin settings if user is admin
    if @user.admin?
      merchants_index = @settings_links.index([ "Merchants", family_merchants_path ])
      @settings_links.insert(merchants_index + 1, [ "Statement Vault", account_statements_path ])
      @settings_links += [
        [ "AI Prompts", settings_ai_prompts_path ],
        [ "API Keys", settings_api_keys_path ]
      ]
    end
  end

  test "Russian settings localize option labels without changing their stored values" do
    @user.update!(locale: "ru")
    @user.family.update!(moniker: "Family", timezone: "Europe/Moscow")

    [ 1400, 390 ].each do |width|
      page.current_window.resize_to(width, 900)
      visit settings_preferences_path
      assert_selector "html[lang='ru']"
      assert_selector "select#user_locale option[value='ru']", text: "Русский (ru)", visible: :all
      assert_selector "input[type=hidden][name='user[family_attributes][timezone]'][value='Europe/Moscow']", visible: :all
      assert_selector "button#timezone_trigger", text: "(+03:00) Москва"
      assert_selector "[role=option][data-value='Europe/Moscow']", text: "(+03:00) Москва", visible: :all
      assert_selector "select#user_family_attributes_month_start_day option[value='1']", text: "1-е число", visible: :all
      assert_selector "select#user_family_attributes_month_start_day option[value='28']", text: "28-е число", visible: :all
      page.scroll_to(find("#investment_contributions_as_spending_label", visible: :all), align: :center)
      assert_text "Считать переводы в инвестиции расходами"
      assert_text "Доллар США"
      assert page.evaluate_script("document.documentElement.scrollWidth <= document.documentElement.clientWidth"), "preferences must fit the viewport"

      visit settings_profile_path
      assert_field "Название семьи", placeholder: "Введите название семьи"
      assert_text "Сброс и удаление"
      assert_no_text "Домохозяйство"
      assert_no_text "Опасная зона"
      assert page.evaluate_script("document.documentElement.scrollWidth <= document.documentElement.clientWidth"), "settings must fit the viewport"
    end

    visit settings_preferences_path
    page.scroll_to(find("#user_family_attributes_month_start_day", visible: :all), align: :center)
    select "20-е число", from: "user_family_attributes_month_start_day"
    assert_selector "select#user_family_attributes_month_start_day option[value='20'][selected]", visible: :all
    assert_equal 20, @user.family.reload.month_start_day
  end

  test "Russian classifier settings fit desktop and mobile without changing option values" do
    @user.update!(locale: "ru")

    [ 1400, 390 ].each do |width|
      page.current_window.resize_to(width, 900)
      visit settings_classifier_path

      assert_selector "html[lang='ru']"
      assert_selector "h1", text: "Классификатор"
      assert_text "Сопоставитель"
      assert_text "Учитывать заметки"
      assert_selector "input[name='bayes_settings[word_split]'][value='ascii']", visible: :all
      assert_no_selector ".translation_missing"
      assert page.evaluate_script("document.documentElement.scrollWidth <= document.documentElement.clientWidth"), "classifier settings must fit the viewport"
      save_screenshot(Rails.root.join("tmp/screenshots/russian-classifier-#{width}.png"))
    end
  end

  test "can access settings from sidebar" do
    VCR.use_cassette("git_repository_provider/fetch_latest_release_notes") do
      open_settings_from_sidebar
      assert_selector "h1", text: "Accounts"
      assert_current_path accounts_path, ignore_query: true

      @settings_links.each do |name, path|
        click_link name, match: :first
        assert_selector "h1", text: name
        assert_current_path path
      end
    end
  end

  test "can update self hosting settings" do
    sign_in users(:sure_support_staff)
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    Provider::Registry.stubs(:get_provider).with(:openai).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:anthropic).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:twelve_data).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:yahoo_finance).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:rentcast).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:realie).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:chimnie).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:terrascoutx).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:github).returns(stub(fetch_latest_release_notes: nil, fetch_release_notes: nil))
    open_settings_from_sidebar
    assert_selector "li", text: "Self-Hosting"
    click_link "Self-Hosting", match: :first
    assert_current_path settings_hosting_path
    assert_selector "h1", text: "Self-Hosting"
    find("select#setting_onboarding_state").select("Invite-only")
    within("select#setting_onboarding_state") do
      assert_selector "option[selected]", text: "Invite-only"
    end
    click_button "Generate new code"
    assert_selector 'span[data-clipboard-target="source"]', visible: true, count: 1 # invite code copy widget
    copy_button = find('button[data-action="clipboard#copy"]', match: :first) # Find the first copy button (adjust if needed)
    page.execute_script("Object.defineProperty(navigator, 'clipboard', { value: { writeText: () => Promise.resolve() }, writable: true, configurable: true })") # Mock clipboard API due to browser security restrictions in tests
    copy_button.click
    assert_selector 'span[data-clipboard-target="iconSuccess"]', visible: true, count: 1 # text copied and icon changed to checkmark
  end

  test "does not show payment link if self hosting" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    open_settings_from_sidebar
    assert_no_selector "li", text: I18n.t("settings.settings_nav.payment_label")
  end

  # Escape is also the settings nav's hotkey back to the page before settings.
  test "Escape closes an open dialog instead of leaving settings" do
    visit settings_api_keys_path
    click_on I18n.t("settings.api_keys.index.revoke_key"), match: :first
    assert_selector "dialog#confirm-dialog[open]"

    page.send_keys(:escape)

    assert_no_selector "dialog#confirm-dialog[open]"
    assert_current_path settings_api_keys_path
  end

  test "searching settings finds a setting by its own text and opens its page with the keyboard" do
    visit settings_profile_path

    fill_in I18n.t("settings.settings_search.placeholder"), with: "two-fa"

    mfa_title = I18n.t("settings.securities.show.mfa_title")
    assert_selector "[role=option][aria-selected=true]", text: mfa_title
    assert_selector "[role=option][aria-selected=true]", text: I18n.t("settings.settings_nav.security_label")
    assert_selector "[role=option][aria-selected=true][href*='#:~:text='][data-turbo=false]"

    page.send_keys(:enter)

    assert_current_path settings_security_path
    assert_selector "h2", text: mfa_title
  end

  test "settings search lists what a setting is called, not the text that describes it" do
    visit settings_profile_path
    search = find_field(I18n.t("settings.settings_search.placeholder"))

    search.fill_in with: "two-fa"
    assert_selector "[data-settings-search-target=results] [role=option]", text: I18n.t("settings.securities.show.mfa_title")

    search.fill_in with: I18n.t("settings.securities.show.mfa_description")
    assert_selector "[data-settings-search-target=empty]", text: I18n.t("settings.settings_search.no_results")
    assert_no_selector "[data-settings-search-target=results] [role=option]"
  end

  test "settings search finds the name of a toggle but not its description" do
    visit settings_profile_path
    search = find_field(I18n.t("settings.settings_search.placeholder"))

    search.fill_in with: I18n.t("settings.preferences.show.investment_contributions_as_spending")
    assert_selector "[data-settings-search-target=results] [role=option]", text: I18n.t("settings.preferences.show.investment_contributions_as_spending")

    search.fill_in with: I18n.t("settings.preferences.show.investment_contributions_as_spending_hint")
    assert_selector "[data-settings-search-target=empty]"
  end

  test "settings search names a preview toggle without its badge" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    visit settings_profile_path
    search = find_field(I18n.t("settings.settings_search.placeholder"))

    search.fill_in with: I18n.t("settings.preferences.show.personal_budgets")
    assert_selector "[data-settings-search-target=results] [data-slot=title]", exact_text: I18n.t("settings.preferences.show.personal_budgets")
  end

  test "settings search skips the body of a closed disclosure but keeps its summary" do
    @user.setup_mfa!
    @user.enable_mfa!
    visit settings_profile_path
    search = find_field(I18n.t("settings.settings_search.placeholder"))

    search.fill_in with: I18n.t("settings.securities.show.disable_mfa")
    assert_selector "[data-settings-search-target=results] [role=option]", text: I18n.t("settings.securities.show.disable_mfa")

    search.fill_in with: I18n.t("settings.securities.show.disable_mfa_password_label")
    assert_selector "[data-settings-search-target=empty]"
  end

  test "settings search lists pages first when their name matches and reports when nothing matches" do
    visit settings_profile_path
    search = find_field(I18n.t("settings.settings_search.placeholder"))

    search.fill_in with: "sec"
    assert_selector "[role=option][aria-selected=true]", text: I18n.t("settings.settings_nav.security_label")

    search.fill_in with: "zzzz"
    assert_selector "[data-settings-search-target=empty]", text: I18n.t("settings.settings_search.no_results")
    assert_no_selector "[data-settings-search-target=results] [role=option]"
  end

  test "slash focuses settings search and Escape clears it before leaving the field" do
    visit settings_profile_path

    # Selenium treats a lone "/" as a file path, so send the keydown directly.
    page.execute_script('document.body.dispatchEvent(new KeyboardEvent("keydown", { key: "/", bubbles: true }))')
    assert_selector "input[type=search]:focus"

    page.send_keys("tags")
    assert_selector "[data-settings-search-target=item]:not(.hidden)", text: I18n.t("settings.settings_nav.tags_label")

    page.send_keys(:escape)
    assert_field I18n.t("settings.settings_search.placeholder"), with: ""
    assert_current_path settings_profile_path
    assert_selector "nav", text: I18n.t("settings.settings_nav.tags_label")
  end

  test "does not show admin settings to non-admin users" do
    VCR.use_cassette("git_repository_provider/fetch_latest_release_notes") do
      # Visit accounts path directly as non-admin user to avoid user menu issues
      visit new_session_path
      within %(form[action='#{sessions_path}']) do
        fill_in "Email", with: users(:family_member).email
        fill_in "Password", with: user_password_test
        click_on "Log in"
      end

      # Go directly to accounts (settings) page
      visit accounts_path

      # Assert that admin-only settings are not present in the navigation
      assert_no_selector "li", text: "AI Prompts"
      assert_no_selector "li", text: "API Keys"
      assert_no_selector "li", text: "Bank sync"
      assert_no_selector "li", text: "Statement Vault"
    end
  end

  test "pending invitation rows fit a phone" do
    with_self_hosting do
      invitations = pending_invitations_with_a_long_email
      page.current_window.resize_to(390, 844)
      visit settings_profile_path

      invitations.each { |invitation| assert_invitation_row_fits(invitation, 390) }
      assert_settings_do_not_scroll_sideways
    end
  end

  # From md the settings nav sits beside the content, so an 800px window leaves
  # the row less room than a 760px one does.
  test "pending invitation rows fit beside the settings nav" do
    with_self_hosting do
      invitations = pending_invitations_with_a_long_email
      page.current_window.resize_to(800, 900)
      visit settings_profile_path

      invitations.each { |invitation| assert_invitation_row_fits(invitation, 800) }
      assert_settings_do_not_scroll_sideways
    end
  end

  # Without self-hosting there is no link box, so the delete button is the
  # row's only control and a long email alone must not push it off.
  test "pending invitation rows fit a phone without the invitation link" do
    invitations = pending_invitations_with_a_long_email
    page.current_window.resize_to(390, 844)
    visit settings_profile_path

    invitations.each do |invitation|
      within("##{dom_id(invitation)}") do
        assert_no_selector "input[type=text]", visible: :all
        delete = find("form[action='#{invitation_path(invitation)}'] button", visible: :all)
        rect = delete.evaluate_script("this.getBoundingClientRect().toJSON()")
        assert rect["right"] <= 390, "expected #{invitation.email}'s delete button inside 390px, right edge at #{rect['right']}"
        assert delete.visible?, "expected #{invitation.email}'s delete button to be visible"
        assert_same_line find("p", text: invitation.email), delete
      end
    end
    assert_settings_do_not_scroll_sideways
  end

  # A member sees the pending rows but none of the admin's controls, with or
  # without self-hosting.
  test "pending invitation rows show a member no controls and fit a phone" do
    invitations = pending_invitations_with_a_long_email
    Capybara.reset_sessions!
    sign_in users(:family_member)
    page.current_window.resize_to(390, 844)

    # Managed first: with_self_hosting's stub lasts to the end of the test.
    assert_member_sees_no_invitation_controls(invitations, hosted: false)
    with_self_hosting { assert_member_sees_no_invitation_controls(invitations, hosted: true) }
  end

  # The row's layout follows the household list's own width, not the window's.
  test "pending invitation rows stack below the container breakpoint and share a line above it" do
    with_self_hosting do
      invitation = invitations(:one)
      page.current_window.resize_to(1440, 900)
      visit settings_profile_path
      list = find("##{dom_id(invitation)}").find(:xpath, "..")

      list.execute_script("this.style.width = '660px'")
      within("##{dom_id(invitation)}") do
        email = find("p", text: invitation.email).evaluate_script("this.getBoundingClientRect().bottom")
        input = find("input[type=text]").evaluate_script("this.getBoundingClientRect().top")
        assert input >= email, "expected the link line under the email at 660px, input top #{input}, email bottom #{email}"
      end

      list.execute_script("this.style.width = '690px'")
      within("##{dom_id(invitation)}") do
        assert_same_line find("p", text: invitation.email), find("input[type=text]")
      end
    end
  end

  test "pending invitation rows keep the link on the email's line on desktop" do
    with_self_hosting do
      invitations = pending_invitations_with_a_long_email
      page.current_window.resize_to(1440, 900)
      visit settings_profile_path

      invitations.each do |invitation|
        assert_invitation_row_fits(invitation, 1440)
        within("##{dom_id(invitation)}") do
          input = find("input[type=text]", visible: :visible)

          assert_in_delta 288, input.evaluate_script("this.getBoundingClientRect().width"), 0.5, "expected #{invitation.email}'s link box at 288px"
          assert_same_line find("p", text: invitation.email, visible: :visible), input
        end
      end
    end
  end

  private

    def assert_member_sees_no_invitation_controls(invitations, hosted:)
      visit settings_profile_path

      invitations.each do |invitation|
        row = find("##{dom_id(invitation)}")
        assert_equal 1, row.evaluate_script("this.children.length"), "expected only the email group in #{invitation.email}'s row (self-hosted: #{hosted})"
        within(row) do
          assert_no_selector "input[type=text]", visible: :all
          assert_no_selector "button[data-action='clipboard#copy']", visible: :all
          assert_no_selector "form[action='#{invitation_path(invitation)}']", visible: :all
        end
        limit = [ row.evaluate_script("this.getBoundingClientRect().right"), 390 ].min
        [ row.find("p", text: invitation.email, visible: :all), row.find("span[title='#{I18n.t("settings.profiles.show.pending")}']", visible: :all) ].each do |el|
          right = el.evaluate_script("this.getBoundingClientRect().right")
          assert right <= limit, "expected #{invitation.email}'s row content inside #{limit}px, right edge at #{right} (self-hosted: #{hosted})"
        end
      end
      assert_settings_do_not_scroll_sideways
    end

    def pending_invitations_with_a_long_email
      long = Invitation.create!(
        family: @user.family, inviter: @user, role: "member",
        email: "#{'a' * 48}@example.com"
      )
      [ invitations(:one), invitations(:two), long ]
    end

    def assert_invitation_row_fits(invitation, viewport_width)
      row_right = find("##{dom_id(invitation)}").evaluate_script("this.getBoundingClientRect().right")
      limit = [ row_right, viewport_width ].min
      within("##{dom_id(invitation)}") do
        # Found regardless of visibility, so a control clipped off the edge
        # reports where it is rather than only that it can't be seen.
        [ find("button[data-action='clipboard#copy']", visible: :all), find("form[action='#{invitation_path(invitation)}'] button", visible: :all) ].each do |control|
          rect = control.evaluate_script("this.getBoundingClientRect().toJSON()")
          assert rect["width"] > 0, "expected a control with width in #{invitation.email}'s row"
          assert rect["right"] <= limit, "expected #{invitation.email}'s control inside its row and #{viewport_width}px, right edge at #{rect['right']}, limit #{limit}"
          assert control.visible?, "expected #{invitation.email}'s control to be visible"
        end
      end
    end

    def assert_same_line(a, b)
      ra = a.evaluate_script("this.getBoundingClientRect().toJSON()")
      rb = b.evaluate_script("this.getBoundingClientRect().toJSON()")
      assert rb["top"] < ra["bottom"] && rb["bottom"] > ra["top"],
        "expected one line, got #{ra.slice('top', 'bottom')} and #{rb.slice('top', 'bottom')}"
    end

    def assert_settings_do_not_scroll_sideways
      widths = find("[data-controller='settings-scroll']").evaluate_script("[this.scrollWidth, this.clientWidth]")
      assert widths[0] <= widths[1], "expected no sideways overflow, scrollWidth #{widths[0]} > clientWidth #{widths[1]}"
    end

    def open_settings_from_sidebar
      user_menu = find("div[data-testid=user-menu]", match: :first, visible: :visible)
      within user_menu do
        find("[data-DS--popover-target='button']", match: :first).click
        click_link "Settings", match: :first
      end
    end
end
