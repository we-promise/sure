require "test_helper"

class Settings::AppearancesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    sign_in @user
  end

  test "shows the account list settings to preview users only" do
    get settings_appearance_path
    assert_select "select[name='user[account_grouping_sidebar]']"

    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    get settings_appearance_path
    assert_select "select[name='user[account_grouping_sidebar]']", count: 0
  end

  test "stores a valid grouping dimension per view and drops unknown ones" do
    patch settings_appearance_path, params: { user: { account_grouping_sidebar: "institution", account_grouping_dashboard: "custom_group" } }
    assert_redirected_to settings_appearance_path

    @user.reload
    assert_equal "institution", @user.account_grouping_for(:sidebar)
    assert_equal "custom_group", @user.account_grouping_for(:dashboard)

    patch settings_appearance_path, params: { user: { account_grouping_sidebar: "name; drop table" } }
    @user.reload
    assert_nil @user.account_grouping_for(:sidebar)
    assert_equal "custom_group", @user.account_grouping_for(:dashboard)

    patch settings_appearance_path, params: { user: { account_grouping_dashboard: "" } }
    assert_nil @user.reload.account_grouping_for(:dashboard)
  end

  test "stores the first level per view and falls back to the account type" do
    patch settings_appearance_path, params: { user: { account_grouping_primary_sidebar: "institution", account_grouping_sidebar: "account_type" } }

    @user.reload
    assert_equal "institution", @user.account_grouping_primary_for(:sidebar)
    assert_equal "account_type", @user.account_grouping_for(:sidebar)
    assert_equal "account_type", @user.account_grouping_primary_for(:dashboard)

    patch settings_appearance_path, params: { user: { account_grouping_primary_sidebar: "bogus" } }
    assert_equal "account_type", @user.reload.account_grouping_primary_for(:sidebar)
  end

  test "a second level equal to the first level reads as none" do
    @user.update!(preferences: @user.preferences.merge(
      "account_grouping_primary" => { "sidebar" => "currency" },
      "account_grouping" => { "sidebar" => "currency" }
    ))

    assert_nil @user.account_grouping_for(:sidebar)
  end

  test "renders another first level in the sidebar and on the dashboard" do
    accounts(:depository).update!(institution_name: "ING")
    @user.update!(preferences: @user.preferences.merge("account_grouping_primary" => { "sidebar" => "institution", "dashboard" => "institution" }))

    get root_path

    assert_response :success
    assert_select "#account-sidebar-tabs", text: /ING/
    assert_select "#balance-sheet details[data-group-key^='asset_institution_']"
    assert_select "#balance-sheet details[data-group-key='depository']", count: 0
  end

  test "keeps assets and debts apart in the all tab when another first level leaves both unset" do
    @user.update!(preferences: @user.preferences.merge("account_grouping_primary" => { "sidebar" => "custom_group" }))
    none = I18n.t("account_grouping.none")

    get root_path

    assert_response :success
    sections = css_select("#account-sidebar-tabs [data-sidebar-classification]").map { |node| node["data-sidebar-classification"] }
    assert_equal %w[asset liability], sections.uniq
    %w[asset liability].each do |classification|
      assert_select "#account-sidebar-tabs [data-sidebar-classification='#{classification}'] [data-group-key^='#{classification}_custom_group_']", text: /#{none}/
    end
  end

  test "keeps the all tab flat when grouped by account type" do
    get root_path

    assert_response :success
    assert_select "#account-sidebar-tabs [data-sidebar-classification]", count: 0
  end

  test "keeps other preferences when saving the grouping" do
    @user.update!(preferences: @user.preferences.merge("always_expanded_account_groups" => [ "depository" ]))

    patch settings_appearance_path, params: { user: { account_grouping_sidebar: "currency" } }

    assert_equal [ "depository" ], @user.reload.always_expanded_account_groups
  end

  test "renames the custom group field and resets it when blank" do
    patch settings_appearance_path, params: { user: { custom_account_group_label: "  Purpose " } }
    assert_equal "Purpose", @user.reload.custom_account_group_label

    patch settings_appearance_path, params: { user: { custom_account_group_label: "" } }
    assert_equal I18n.t("account_grouping.dimensions.custom_group"), @user.reload.custom_account_group_label
  end

  test "drops NUL bytes from the custom group field name" do
    patch settings_appearance_path, params: { user: { custom_account_group_label: "Pur\u0000pose" } }

    assert_redirected_to settings_appearance_path
    assert_equal "Purpose", @user.reload.custom_account_group_label
  end

  test "renders the second level in the sidebar and on the dashboard" do
    accounts(:depository).update!(institution_name: "ING")
    @user.update!(preferences: @user.preferences.merge("account_grouping" => { "sidebar" => "institution", "dashboard" => "institution" }))

    get root_path

    assert_response :success
    assert_select "#account-sidebar-tabs [data-subgroup-key='ing']"
    assert_select "#balance-sheet [data-subgroup-key='ing']"
  end

  test "ignores the stored grouping without preview access" do
    accounts(:depository).update!(institution_name: "ING")
    @user.update!(preferences: @user.preferences.merge(
      "preview_features_enabled" => false,
      "account_grouping" => { "sidebar" => "institution", "dashboard" => "institution" }
    ))

    get root_path

    assert_response :success
    assert_select "[data-subgroup-key]", count: 0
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
  private
    def assert_no_selector_for_group_by_date
      assert_select "input#user_transactions_group_by_date", count: 0
    end
end
