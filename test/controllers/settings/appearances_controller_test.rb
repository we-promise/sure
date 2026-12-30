require "test_helper"

class Settings::AppearancesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "group by date toggle is hidden when compact table is disabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => false))

    get settings_appearance_url

    assert_response :success
    assert_no_selector_for_group_by_date
  end

  test "group by date toggle is shown when compact table is enabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true))

    get settings_appearance_url

    assert_response :success
    assert_select "input#user_transactions_group_by_date"
  end

  test "group by date toggle is hidden when preview features are disabled entirely" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false, "transactions_compact" => true))

    get settings_appearance_url

    assert_response :success
    assert_no_selector_for_group_by_date
  end

  test "show notes toggle is shown when compact table is enabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true))

    get settings_appearance_url

    assert_response :success
    assert_select "input#user_transactions_show_notes"
  end

  test "show notes toggle is shown without the compact table and preview features" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false, "transactions_compact" => false))

    get settings_appearance_url

    assert_response :success
    assert_select "input#user_transactions_show_notes"
  end

  test "show notes switch is named and described by its row" do
    get settings_appearance_url

    assert_response :success
    switch = css_select("input#user_transactions_show_notes").first
    assert_select "p##{switch["aria-labelledby"]}", text: I18n.t("settings.appearances.show.show_notes_title")
    assert_select "p##{switch["aria-describedby"]}", text: I18n.t("settings.appearances.show.show_notes_description")
  end

  test "show notes toggle is off by default" do
    get settings_appearance_url

    assert_response :success
    assert_select "input#user_transactions_show_notes:not([checked])"
  end

  test "updating show notes persists the preference" do
    patch settings_appearance_url, params: { user: { transactions_show_notes: "1" } }

    assert_redirected_to settings_appearance_url
    assert @user.reload.transactions_show_notes?
  end

  test "admin can enable auto-generate transaction names for the whole family" do
    sign_in users(:family_admin)
    families(:dylan_family).update!(auto_generate_transaction_names: false)

    patch settings_appearance_path, params: { family: { auto_generate_transaction_names: "1" } }

    assert_redirected_to settings_appearance_path
    assert families(:dylan_family).reload.auto_generate_transaction_names?
  end

  test "admin can disable auto-generate transaction names for the whole family" do
    sign_in users(:family_admin)
    families(:dylan_family).update!(auto_generate_transaction_names: true)

    patch settings_appearance_path, params: { family: { auto_generate_transaction_names: "0" } }

    assert_redirected_to settings_appearance_path
    assert_not families(:dylan_family).reload.auto_generate_transaction_names?
  end

  test "non-admin family member cannot change the family-wide setting" do
    sign_in users(:family_member)
    families(:dylan_family).update!(auto_generate_transaction_names: false)

    patch settings_appearance_path, params: { family: { auto_generate_transaction_names: "1" } }

    assert_redirected_to settings_appearance_path
    assert_not families(:dylan_family).reload.auto_generate_transaction_names?
  end

  test "the bottom bar section offers a checkbox per entry the user can see, with Home always on" do
    user = users(:family_admin)
    set_preview(user, false)
    user.family.update!(assistant_type: "builtin")
    user.update_bottom_bar(hidden: %w[reports])
    sign_in user

    get settings_appearance_path

    assert_response :success
    assert_select "input[type=checkbox][name=?][checked][disabled]", "user[bottom_bar][home]", count: 1
    assert_select "input[type=hidden][name=?]", "user[bottom_bar][home]", count: 0
    %w[transactions plan assistant].each do |key|
      assert_select "input[type=hidden][name=?][value='0']", "user[bottom_bar][#{key}]", count: 1
      assert_select "input[type=checkbox][name=?][value='1'][checked]:not([disabled])", "user[bottom_bar][#{key}]", count: 1
    end
    assert_select "input[type=checkbox][name=?]:not([checked])", "user[bottom_bar][reports]", count: 1
    # Preview-gated entries the user cannot see are not offered.
    assert_select "input[name=?]", "user[bottom_bar][bills]", count: 0
    assert_select "input[name=?]", "user[bottom_bar][portfolio]", count: 0
  end

  # Intro mode has its own two-entry bar, which the setting does not filter.
  test "the bottom bar section is not offered in intro mode" do
    sign_in users(:intro_user)

    get settings_appearance_path

    assert_response :success
    assert_select "input[name^='user[theme]']", minimum: 1
    assert_select "input[name^='user[bottom_bar]']", count: 0
    assert_no_match I18n.t("settings.appearances.show.bottom_bar_title"), response.body
  end

  test "saving the bottom bar hides the unchecked entries" do
    user = users(:family_admin)
    sign_in user

    patch settings_appearance_path, params: { user: { bottom_bar: bar_params(bills: "0", reports: "0", portfolio: "0") } }

    assert_redirected_to settings_appearance_path
    assert_equal %w[bills reports portfolio], user.reload.bottom_bar_hidden_keys
  end

  test "saving the bottom bar with everything but Portfolio checked clears the preference" do
    user = users(:family_admin)
    user.update_bottom_bar(hidden: %w[bills reports])
    sign_in user

    patch settings_appearance_path, params: { user: { bottom_bar: bar_params(portfolio: "0") } }

    assert_redirected_to settings_appearance_path
    assert_not user.reload.preferences.key?("bottom_bar_hidden")
  end

  # A disabled checkbox is never submitted and Home has no hidden field, so
  # unchecking everything posts "0" for every other entry; a forged "0" for
  # Home is ignored and Home stays on the bar.
  test "saving the bottom bar with everything but Home unchecked leaves Home alone on the bar" do
    user = users(:family_admin)
    set_preview(user, true)
    user.family.update!(assistant_type: "builtin")
    sign_in user

    choices = User::BOTTOM_BAR_KEYS.index_with { "0" }
    patch settings_appearance_path, params: { user: { bottom_bar: choices } }

    assert_equal %w[transactions bills reports plan portfolio assistant], user.reload.bottom_bar_hidden_keys

    get root_path
    assert_equal [ root_path ], bottom_bar_hrefs
  end

  test "a form without the bottom bar fields leaves the hidden entries alone" do
    user = users(:family_admin)
    user.update_bottom_bar(hidden: %w[reports])
    sign_in user

    patch settings_appearance_path, params: { user: { dashboard_two_column: "1" } }

    assert_equal %w[reports portfolio], user.reload.bottom_bar_hidden_keys
  end

  test "a hidden entry leaves the bottom bar but stays in the sidebar" do
    user = users(:family_admin)
    set_preview(user, true)
    sign_in user

    get root_path
    assert_includes bottom_bar_hrefs, reports_path
    assert_includes bottom_bar_hrefs, bills_path

    user.update_bottom_bar(hidden: %w[reports bills])
    get root_path

    assert_not_includes bottom_bar_hrefs, reports_path
    assert_not_includes bottom_bar_hrefs, bills_path
    assert_includes bottom_bar_hrefs, transactions_path
    assert_includes sidebar_hrefs, reports_path
    assert_includes sidebar_hrefs, bills_path
  end

  test "an entry that is unavailable anyway stays off the bottom bar whatever the preference says" do
    user = users(:family_admin)
    user.family.update!(recurring_transactions_disabled: true)
    set_preview(user, true)
    user.update_bottom_bar(hidden: %w[reports], shown: %w[portfolio])
    sign_in user

    get root_path
    assert_not_includes bottom_bar_hrefs, bills_path
    assert_includes bottom_bar_hrefs, portfolio_path

    set_preview(user, false)
    get root_path
    assert_not_includes bottom_bar_hrefs, bills_path
    assert_not_includes bottom_bar_hrefs, portfolio_path
    assert_not_includes sidebar_hrefs, portfolio_path
  end

  test "Portfolio can only be added to a full bar once another entry is taken off" do
    user = users(:family_admin)
    set_preview(user, true)
    user.family.update!(assistant_type: "builtin")
    sign_in user

    get root_path
    assert_equal ApplicationHelper::BOTTOM_BAR_LIMIT, bottom_bar_hrefs.size
    get settings_appearance_path
    assert_select "input[type=checkbox][name=?][disabled]:not([checked])", "user[bottom_bar][portfolio]", count: 1
    assert_select "input[type=checkbox][name=?][checked]:not([disabled])", "user[bottom_bar][reports]", count: 1

    patch settings_appearance_path, params: { user: { bottom_bar: bar_params(reports: "0", portfolio: "0") } }
    get settings_appearance_path
    assert_select "input[type=checkbox][name=?]:not([disabled]):not([checked])", "user[bottom_bar][portfolio]", count: 1

    patch settings_appearance_path, params: { user: { bottom_bar: bar_params(reports: "0") } }
    get root_path
    assert_equal ApplicationHelper::BOTTOM_BAR_LIMIT, bottom_bar_hrefs.size
    assert_includes bottom_bar_hrefs, portfolio_path
    get settings_appearance_path
    assert_select "input[type=checkbox][name=?][disabled]:not([checked])", "user[bottom_bar][reports]", count: 1
  end

  # A form sent from an old page, or an entry that becomes available later (the
  # assistant switched on), can leave seven chosen.
  test "Portfolio gives way when more entries are chosen than the bar holds" do
    user = users(:family_admin)
    set_preview(user, true)
    user.family.update!(assistant_type: "builtin")
    sign_in user

    patch settings_appearance_path, params: { user: { bottom_bar: bar_params } }
    get root_path
    assert_equal ApplicationHelper::BOTTOM_BAR_LIMIT, bottom_bar_hrefs.size
    assert_not_includes bottom_bar_hrefs, portfolio_path
    assert_includes bottom_bar_hrefs, chats_path

    get settings_appearance_path
    assert_select "input[type=checkbox][name=?][disabled]:not([checked])", "user[bottom_bar][portfolio]", count: 1
    # Locked, so it posts nothing: the choice is kept for when there is room.
    assert_select "input[type=hidden][name=?]", "user[bottom_bar][portfolio]", count: 0

    patch settings_appearance_path, params: { user: { bottom_bar: bar_params(reports: "0").except("portfolio") } }
    get root_path
    assert_includes bottom_bar_hrefs, portfolio_path
  end

  private
    def set_preview(user, enabled)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => enabled))
    end

    # Every entry checked unless overridden; Home is never posted.
    def bar_params(**overrides)
      (User::BOTTOM_BAR_KEYS - [ "home" ]).index_with { "1" }.merge(overrides.stringify_keys)
    end

    def bottom_bar_hrefs
      css_select("nav[data-viewport-target=bottomNav] a").map { |link| link["href"] }
    end

    def sidebar_hrefs
      css_select("[data-testid=desktop-nav] li a").map { |link| link["href"] }
    end

    def assert_no_selector_for_group_by_date
      assert_select "input#user_transactions_group_by_date", count: 0
    end
end
