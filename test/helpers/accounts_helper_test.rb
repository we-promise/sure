require "test_helper"

class AccountsHelperTest < ActionView::TestCase
  include AccountsHelper

  setup do
    @user = users(:family_admin)
    Current.session = @user.sessions.create!
    @family = @user.family
  end

  teardown { Current.session = nil }

  test "a sidebar logo's wrapper id stays the same through the day, as its stored logo's URL does" do
    account = accounts(:depository)
    account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "logo.png", content_type: "image/png")
    ActiveStorage.stubs(:urls_expire_in).returns(7.days)

    first_url = first_id = nil
    travel_to Time.zone.local(2026, 11, 10, 9) do
      first_url, first_id = account.logo_url, sidebar_logo_wrapper_id("asset_depository", account, "#000")

      travel 8.hours
      assert_equal first_url, Account.find(account.id).logo_url
      assert_equal first_id, sidebar_logo_wrapper_id("asset_depository", Account.find(account.id), "#000")
    end

    account.logo.attach(io: file_fixture("profile_image.png").open, filename: "other.png", content_type: "image/png")
    assert_not_equal first_id, sidebar_logo_wrapper_id("asset_depository", account.reload, "#000"), "another image is another logo"
  end

  # A kept logo keeps the URL it was rendered with. One that hasn't loaded yet
  # (in a closed group) must not be kept past that URL's expiry.
  test "a sidebar logo's wrapper id changes from one day to the next where stored logo URLs expire" do
    account = accounts(:depository)
    account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "logo.png", content_type: "image/png")
    ActiveStorage.stubs(:urls_expire_in).returns(7.days)

    travel_to Time.zone.local(2026, 11, 10, 9) do
      morning = sidebar_logo_wrapper_id("asset_depository", Account.find(account.id), "#000")

      travel 8.hours
      assert_equal morning, sidebar_logo_wrapper_id("asset_depository", Account.find(account.id), "#000")

      travel 1.day
      assert_not_equal morning, sidebar_logo_wrapper_id("asset_depository", Account.find(account.id), "#000")
    end
  end

  # The same image uploaded again is a new blob, and the old one is purged: a
  # kept wrapper would point at the purged blob.
  test "a sidebar logo's wrapper id changes when the same image is uploaded again" do
    account = accounts(:depository)
    account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "logo.png", content_type: "image/png")
    first_id = sidebar_logo_wrapper_id("asset_depository", account.reload, "#000")

    account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "logo.png", content_type: "image/png")

    assert_not_equal first_id, sidebar_logo_wrapper_id("asset_depository", account.reload, "#000")
  end

  test "sidebar cache key changes with the Brandfetch client id" do
    Setting.stubs(:brand_fetch_client_id).returns(nil)
    without_key = account_sidebar_tabs_cache_key(family: @family, active_tab: "all", mobile: false)

    Setting.stubs(:brand_fetch_client_id).returns("test-client-id")
    with_key = account_sidebar_tabs_cache_key(family: @family, active_tab: "all", mobile: false)

    assert_not_equal without_key, with_key

    Setting.stubs(:brand_fetch_client_id).returns("other-client-id")
    other_key = account_sidebar_tabs_cache_key(family: @family, active_tab: "all", mobile: false)
    assert_not_equal with_key, other_key

    Setting.stubs(:brand_fetch_logo_size).returns(120)
    assert_not_equal other_key, account_sidebar_tabs_cache_key(family: @family, active_tab: "all", mobile: false)
  end

  # Totals drawn before a rate was stored must not outlive its arrival.
  test "sidebar cache key changes when a rate its totals lacked is stored" do
    accounts(:depository).update!(currency: "CHF")
    # Each call is another page.
    key = -> { @sidebar_rate_dates = nil; account_sidebar_tabs_cache_key(family: @family, active_tab: "all", mobile: false) }
    ExchangeRate.create!(from_currency: "CHF", to_currency: "USD", date: Date.current - 30, rate: 1.1)
    without = key.call

    ExchangeRate.create!(from_currency: "SEK", to_currency: "USD", date: Date.current, rate: 0.1)
    assert_equal without, key.call, "no account is in SEK"

    # A provider can answer with a quote some days old.
    ExchangeRate.create!(from_currency: "CHF", to_currency: "USD", date: Date.current - 7, rate: 1.2)
    assert_not_equal without, key.call
  end

  # The totals take the latest rate by today or, without one, the first after,
  # so either arriving has to change the key.
  test "the sidebar key changes when a rate the totals would read arrives" do
    accounts(:depository).update!(currency: "CHF")
    keys = [ nil, 3, 1, 0 ].map do |days|
      ExchangeRate.create!(from_currency: "CHF", to_currency: "USD", date: days.days.from_now.to_date, rate: 1.1) if days
      @sidebar_rate_dates = nil
      account_sidebar_tabs_cache_key(family: @family, active_tab: "all", mobile: false)
    end

    assert_equal keys.uniq, keys
  end

  # One page draws the sidebar twice, for a phone and for a desktop, from the
  # same totals. With the rate in the second key only, the old totals would be
  # kept as if they had it.
  test "a rate stored while a page renders is in neither of its sidebar keys" do
    accounts(:depository).update!(currency: "CHF")
    key = ->(mobile) { account_sidebar_tabs_cache_key(family: @family, active_tab: "all", mobile: mobile) }
    before = key.call(false)
    phone = key.call(true)

    ExchangeRate.create!(from_currency: "CHF", to_currency: "USD", date: Date.current, rate: 1.2)

    assert_equal [ before, phone ], [ key.call(false), key.call(true) ]
  end

  test "logo caption names where the shown icon comes from" do
    account = accounts(:depository)
    account.update!(institution_domain: "tbank.ru")
    Setting.stubs(:brand_fetch_client_id).returns(nil)
    assert_equal I18n.t("accounts.logo_caption.none"), account_logo_caption(account)

    Setting.stubs(:brand_fetch_client_id).returns("test-client-id")
    assert_equal I18n.t("accounts.logo_caption.brandfetch"), account_logo_caption(account)

    account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "tbank.ru.png",
                        metadata: { "logo_source" => "yandex", "logo_auto" => true })
    assert_equal I18n.t("accounts.logo_caption.yandex"), account_logo_caption(account)

    account.update!(logo_selection: "brandfetch")
    assert_equal I18n.t("accounts.logo_caption.brandfetch"), account_logo_caption(account)
  end

  test "sidebar cache key changes with the account order" do
    @user.update!(default_account_order: "name_asc")
    name_key = sidebar_key

    @user.update!(default_account_order: "balance_desc")

    assert_not_equal name_key, sidebar_key
  end

  test "sidebar cache key changes when the manual order changes" do
    @user.update!(default_account_order: "manual")
    before = sidebar_key

    @user.update_manual_account_order("depository", [ accounts(:connected).id, accounts(:depository).id ])

    assert_not_equal before, sidebar_key
  end

  test "the sidebar is sortable only when grouped by account type first" do
    @user.update!(default_account_order: "manual")
    assert account_sidebar_sortable?

    @user.update!(preferences: @user.preferences.merge(
      "preview_features_enabled" => true,
      "account_grouping" => { "sidebar" => "institution" }
    ))
    assert account_sidebar_sortable?, "each subgroup is reordered within its type"

    @user.update!(preferences: @user.preferences.merge(
      "account_grouping" => {},
      "account_grouping_primary" => { "sidebar" => "custom_group" }
    ))
    assert_not account_sidebar_sortable?, "another first level mixes account types"

    @user.update!(preferences: @user.preferences.merge("account_grouping_primary" => {}))
    assert account_sidebar_sortable?

    @user.update!(default_account_order: "name_asc")
    assert_not account_sidebar_sortable?
  end

  test "sidebar cache key changes the next day" do
    before = sidebar_key

    travel 1.day do
      assert_not_equal before, sidebar_key
    end
  end

  test "sidebar cache key changes when a provider link is removed" do
    link = AccountProvider.create!(account: accounts(:depository), provider: plaid_accounts(:one))
    before = sidebar_key

    link.destroy!

    assert_not_equal before, sidebar_key
  end

  private
    def sidebar_key
      account_sidebar_tabs_cache_key(family: @user.family, active_tab: "all", mobile: false)
    end
end
