require "test_helper"

# Below lg the breadcrumbs are hidden, so the phone top bar carries a Back
# arrow on pages under the bottom-bar destinations. Its href is the page's
# parent breadcrumb, where it goes when there is no in-app history.
class MobileBackButtonTest < ActionDispatch::IntegrationTest
  BACK = "nav.lg\\:hidden a[data-controller='history-back']".freeze

  setup do
    sign_in users(:family_admin)
  end

  test "an account page links Back to its parent breadcrumb" do
    account = accounts(:depository)
    get account_path(account)
    assert_response :ok

    assert_select BACK, count: 1 do |links|
      assert_equal accounts_path, links.first["href"]
      assert_equal "click->history-back#back", links.first["data-action"]
      # Following the fallback replaces the cold-opened entry, so the parent's
      # own Back doesn't return here.
      assert_equal "replace", links.first["data-turbo-action"]
      # A tap usually goes back through history, so prefetching the parent on touch is wasted.
      assert_equal "false", links.first["data-turbo-prefetch"]
      assert_equal I18n.t("layouts.application.back"), links.first["aria-label"]
    end
  end

  test "a goal page links Back to the goals list" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))

    get goal_path(goals(:vacation_italy))
    assert_response :ok

    assert_select BACK, count: 1 do |links|
      assert_equal goals_path, links.first["href"]
    end
  end

  # Portfolio is in the sidebar but kept off the phone bar, so on a phone it
  # is a page like any other and needs a way back.
  test "a desktop-only destination links Back to its parent" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))

    get portfolio_path
    assert_response :ok

    assert_select BACK, count: 1 do |links|
      assert_equal root_path, links.first["href"]
    end
  end

  # Opening a chat from inside the Assistant tab swaps a frame and leaves the
  # URL on /chats; a chat's own URL is reached from elsewhere, so Back's
  # fallback is the chats list rather than Home.
  test "a chat page links Back to the chats list" do
    [ chat_path(chats(:one)), new_chat_path ].each do |path|
      get path
      assert_response :ok

      assert_select BACK, { count: 1 }, "#{path} is missing its Back arrow" do |links|
        assert_equal chats_path, links.first["href"], path
      end
    end
  end

  test "bottom-bar destinations have no Back arrow" do
    [ root_path, transactions_path, reports_path ].each do |path|
      get path
      assert_response :ok
      assert_select BACK, { count: 0 }, "#{path} shows a Back arrow"
    end
  end

  # Without the preview flag the bottom bar's Budgets entry links /budgets,
  # which redirects to the month's budget, so that page is the tab itself.
  test "the Budgets tab's landing page has no Back arrow" do
    get budgets_path
    follow_redirect!
    assert_response :ok
    assert_equal budget_path(budgets(:one)), path

    assert_select BACK, count: 0
  end

  # Switching month stays inside the Budgets tab, so an earlier month is the
  # tab too.
  test "an earlier month's budget has no Back arrow" do
    previous = Budget.date_to_param(Date.current.prev_month)
    get budget_path(previous)
    assert_response :ok
    assert_equal budget_path(previous), path

    assert_select BACK, count: 0
  end

  test "a budget category below the Budgets tab links Back" do
    get budget_budget_category_path(budgets(:one), BudgetCategory.uncategorized.id)
    assert_response :ok

    assert_select BACK, count: 1 do |links|
      assert_equal root_path, links.first["href"]
    end
  end

  # With the flag the bottom-bar entry is Plan, and a budget sits under it.
  test "a budget links Back to Plan when Plan is the bottom-bar entry" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))

    get budget_path(budgets(:one))
    assert_response :ok

    assert_select BACK, count: 1 do |links|
      assert_equal plan_path, links.first["href"]
    end
  end

  test "a bottom-bar destination with a query string has no Back arrow" do
    get transactions_path(q: { search: "coffee" })
    assert_response :ok

    assert_select BACK, count: 0
  end

  test "the desktop header keeps its breadcrumbs and gains no Back arrow" do
    get account_path(accounts(:depository))
    assert_response :ok

    assert_select "main div.lg\\:flex a[data-controller='history-back']", count: 0
    assert_select "main [data-breadcrumbs] a[href='#{accounts_path}']"
  end
end
