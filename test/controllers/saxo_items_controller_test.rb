require "test_helper"
require Rails.root.join("test/support/saxo_test_helper").to_s

class SaxoItemsControllerTest < ActionDispatch::IntegrationTest
  include SaxoTestHelper
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  test "connection redirects to LIVE Saxo with a temporary state" do
    Setting.saxo_app_key = "test-key"
    Setting.saxo_app_secret = "test-secret"
    post saxo_items_url
    assert_response :redirect
    url = URI.parse(response.location)
    assert_equal "live.logonvalidation.net", url.host
    query = URI.decode_www_form(url.query).to_h
    assert_equal callback_saxo_items_url, query["redirect_uri"]
    assert_equal "test-key", query["client_id"]
    assert SaxoAuthorization.exists?(state_digest: Digest::SHA256.hexdigest(query.fetch("state")))
  end

  test "the new connection dialog offers authorization when configured" do
    Setting.saxo_app_key = "test-key"
    Setting.saxo_app_secret = "test-secret"

    get new_saxo_item_url

    assert_response :success
    assert_select "turbo-frame#modal form[action='#{saxo_items_path}'][method='post']"
    assert_includes response.body, I18n.t("saxo_items.market_data_setup")
  end

  test "market data failures show actionable guidance on the connection card" do
    item = @user.family.saxo_items.create!
    item.syncs.create!(status: "failed", error: SaxoItem::MARKET_DATA_UNAVAILABLE)

    get accounts_url

    assert_response :success
    assert_includes response.body, ERB::Util.html_escape(I18n.t("saxo_items.market_data_unavailable"))
  end

  test "the accounts page renders the Saxo connection as a standard provider card" do
    item = @user.family.saxo_items.create!

    get accounts_url

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(item)} details"
    assert_includes response.body, I18n.t("saxo_items.saxo_item.status_never")
    assert_includes response.body, I18n.t("saxo_items.saxo_item.no_accounts_title")
  end

  test "accounts discovered by a sync are offered for setup on the card" do
    item = @user.family.saxo_items.create!
    item.saxo_accounts.create!(account_id: "123", name: "PEA", currency: "EUR")

    get accounts_url

    assert_select "a[href='#{setup_accounts_saxo_item_path(item)}']"
  end

  test "syncing from the accounts page returns to it" do
    item = @user.family.saxo_items.create!
    SaxoItem.any_instance.expects(:sync_later).once

    post sync_saxo_item_url(item), headers: { "HTTP_REFERER" => accounts_url }

    assert_redirected_to accounts_url
  end

  test "a sync request during a running sync starts nothing" do
    item = @user.family.saxo_items.create!
    SaxoItem.any_instance.stubs(:syncing?).returns(true)
    SaxoItem.any_instance.expects(:sync_later).never

    post sync_saxo_item_url(item), headers: { "HTTP_REFERER" => accounts_url }

    assert_redirected_to accounts_url
  end

  test "the new connection dialog directs unconfigured instances to hosting settings" do
    Setting.saxo_app_key = nil
    Setting.saxo_app_secret = nil

    get new_saxo_item_url

    assert_response :success
    assert_select "turbo-frame#modal a[href='#{settings_hosting_path}']"
    assert_select "form[action='#{saxo_items_path}']", count: 0
  end

  test "non-preview users cannot start authorization" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))
    post saxo_items_url
    assert_redirected_to root_path
  end

  test "an OAuth denial leaves existing connections untouched" do
    item = @user.family.saxo_items.create!(access_token: "access", refresh_token: "refresh")
    state = SaxoAuthorization.begin!(user: @user, item: item, redirect_uri: callback_saxo_items_url)
    assert_no_difference "SaxoItem.count" do
      get callback_saxo_items_url, params: { state: state, error: "access_denied" }
    end
    assert_redirected_to settings_providers_path
    assert_equal "refresh", item.reload.refresh_token
  end

  test "reconnecting a removed connection does not exchange the code" do
    Setting.saxo_app_key = "test-key"
    Setting.saxo_app_secret = "test-secret"
    item = @user.family.saxo_items.create!
    state = SaxoAuthorization.begin!(user: @user, item: item, redirect_uri: callback_saxo_items_url)
    item.update!(scheduled_for_deletion: true)

    get callback_saxo_items_url, params: { state: state, code: "code" }

    assert_redirected_to settings_providers_path
    assert_not_requested :post, "#{Provider::Saxo::AUTH_URL}/token"
  end

  test "an unconfigured instance starts no authorization" do
    Setting.saxo_app_key = nil
    Setting.saxo_app_secret = nil

    assert_no_difference "SaxoAuthorization.count" do
      post saxo_items_url
    end
    assert_redirected_to settings_providers_path
  end

  test "callback records a sanitized token exchange diagnostic" do
    Setting.saxo_app_key = "test-key"
    Setting.saxo_app_secret = "test-secret"
    state = SaxoAuthorization.begin!(user: @user, item: nil, redirect_uri: callback_saxo_items_url)
    stub_request(:post, "#{Provider::Saxo::AUTH_URL}/token").to_return(status: 400,
      body: { error: "invalid_client", error_description: "sensitive-response" }.to_json)

    assert_no_difference "SaxoItem.count" do
      assert_difference "DebugLogEntry.count", 1 do
        get callback_saxo_items_url, params: { state: state, code: "sensitive-code" }
      end
    end

    assert_redirected_to settings_providers_path
    entry = DebugLogEntry.order(:created_at).last
    assert_equal "saxo", entry.provider_key
    assert_equal @user.family, entry.family
    assert_equal({ "stage" => "token_exchange", "reason" => "http_error", "http_status" => 400,
      "oauth_error" => "invalid_client" }, entry.metadata)
    assert_no_match(/sensitive|test-secret/, entry.attributes.to_json)
  end

  test "a different family cannot access an existing connection" do
    other = Family.where.not(id: @user.family_id).first!
    item = other.saxo_items.create!
    post sync_saxo_item_url(item)
    assert_response :not_found
  end

  test "reconnection replaces credentials on the same connection" do
    Setting.saxo_app_key = "test-key"
    item = @user.family.saxo_items.create!(status: :requires_update, refresh_token: "expired")
    state = SaxoAuthorization.begin!(user: @user, item: item, redirect_uri: callback_saxo_items_url)
    Provider::Saxo.expects(:exchange).returns(access_token: "access", refresh_token: "rotated",
      access_expires_at: 20.minutes.from_now, refresh_expires_at: 40.minutes.from_now)
    SaxoItem.any_instance.expects(:sync_later)
    assert_no_difference "SaxoItem.count" do
      get callback_saxo_items_url, params: { state: state, code: "authorization-code" }
    end
    assert_equal "rotated", item.reload.refresh_token
    assert item.good?
  end

  test "a disconnect during the code exchange keeps the credentials removed" do
    Setting.saxo_app_key = "test-key"
    item = @user.family.saxo_items.create!(refresh_token: "old")
    state = SaxoAuthorization.begin!(user: @user, item: item, redirect_uri: callback_saxo_items_url)
    exchange = lambda do |**|
      SaxoItem.where(id: item.id).update_all(access_token: nil, refresh_token: nil, status: "requires_update")
      { access_token: "access", refresh_token: "restored", access_expires_at: 20.minutes.from_now, refresh_expires_at: 40.minutes.from_now }
    end
    SaxoItem.any_instance.expects(:sync_later).never

    Provider::Saxo.stub(:exchange, exchange) do
      get callback_saxo_items_url, params: { state: state, code: "authorization-code" }
    end

    assert_redirected_to settings_providers_path
    assert_nil item.reload.refresh_token
    assert item.requires_update?
  end

  test "disconnect keeps financial accounts and removes credentials" do
    item = @user.family.saxo_items.create!(refresh_token: "old")
    provider_account = item.saxo_accounts.create!(account_id: "123", name: "PEA", currency: "EUR")
    account = link_saxo_account(provider_account)
    delete saxo_item_url(item)
    assert_redirected_to accounts_path
    assert_nil item.reload.refresh_token
    assert_empty account.reload.account_providers
    assert @user.family.accounts.exists?(account.id)
  end

  %w[read_only read_write].each do |permission|
    test "an admin cannot link an investment account shared with #{permission} access" do
      item = connected_item
      target = @user.family.accounts.create!(name: "Shared investment", currency: "EUR", balance: 100,
        owner: users(:family_member), accountable: Investment.new(subtype: "brokerage"))
      target.share_with!(@user, permission: permission)

      assert_no_difference "AccountProvider.count" do
        post link_existing_account_saxo_items_url, params: { saxo_item_id: item.id, account_id: target.id, saxo_account_id: "123" }
      end
      assert_redirected_to accounts_path
      assert_equal BigDecimal("100"), target.reload.balance
    end
  end

  %w[owner full_control].each do |permission|
    test "an admin can link an investment account with #{permission} access" do
      item = connected_item
      owner = permission == "owner" ? @user : users(:family_member)
      target = @user.family.accounts.create!(name: "Writable investment", currency: "EUR", balance: 100,
        owner: owner, accountable: Investment.new(subtype: "brokerage"))
      target.share_with!(@user, permission: permission) unless permission == "owner"
      SaxoItem.any_instance.expects(:sync_later).once

      assert_difference "AccountProvider.count", 1 do
        post link_existing_account_saxo_items_url, params: { saxo_item_id: item.id, account_id: target.id, saxo_account_id: "123" }
      end
      assert_redirected_to accounts_path
      assert_equal target, item.saxo_accounts.find_by!(account_id: "123").account
    end
  end

  test "the provider panel shows connection-wide counts only to a viewer who sees every linked account" do
    Setting.saxo_app_key = "test-key"
    Setting.saxo_app_secret = "test-secret"
    item = @user.family.saxo_items.create!(refresh_token: "refresh")
    own = link_saxo_account(item.saxo_accounts.create!(account_id: "1", name: "Own PEA", currency: "EUR"))
    own.update!(owner: @user)
    summary = I18n.t("saxo_items.sync_status.all_linked", count: 2)
    hidden = @user.family.accounts.create!(name: "Member PEA", currency: "EUR", balance: 0,
      owner: users(:family_member), accountable: Investment.new(subtype: "pea"))
    link_saxo_account(item.saxo_accounts.create!(account_id: "2", name: "Member PEA", currency: "EUR"), hidden)

    get settings_providers_url
    assert_response :success
    assert_select "#saxo-providers-panel"
    assert_not_includes response.body, summary

    hidden.share_with!(@user, permission: "read_only")
    get settings_providers_url
    assert_includes response.body, summary
  end

  test "setting up accounts creates a PEA investment account" do
    item = connected_item
    provider_account = item.saxo_accounts.create!(account_id: "123", name: "Saxo PEA", account_type: "PEA", currency: "EUR")
    SaxoItem.any_instance.stubs(:sync_later)

    get setup_accounts_saxo_item_url(item)
    assert_response :success
    assert_includes response.body, "Saxo PEA"

    post complete_account_setup_saxo_item_url(item), params: { account_types: { provider_account.id => "Investment" } }

    assert_redirected_to accounts_path
    assert_equal "pea", provider_account.reload.account.investment.subtype
  end

  test "callback persists tokens and schedules discovery" do
    Setting.saxo_app_key = "test-key"
    state = SaxoAuthorization.begin!(user: @user, item: nil, redirect_uri: callback_saxo_items_url)
    Provider::Saxo.expects(:exchange).returns(access_token: "access", refresh_token: "refresh",
      access_expires_at: 20.minutes.from_now, refresh_expires_at: 40.minutes.from_now)
    SaxoItem.any_instance.expects(:sync_later)
    assert_difference "@user.family.saxo_items.count" do
      get callback_saxo_items_url, params: { state: state, code: "authorization-code" }
    end
    assert_redirected_to accounts_path
  end

  test "callback creates the connection when Saxo returns 201" do
    Setting.saxo_app_key = "test-key"
    Setting.saxo_app_secret = "test-secret"
    state = SaxoAuthorization.begin!(user: @user, item: nil, redirect_uri: callback_saxo_items_url)
    stub_request(:post, "#{Provider::Saxo::AUTH_URL}/token").to_return(status: 201, body: {
      access_token: "access", refresh_token: "refresh", expires_in: 1200, refresh_token_expires_in: 2400
    }.to_json)
    SaxoItem.any_instance.expects(:sync_later)

    assert_difference "@user.family.saxo_items.count", 1 do
      get callback_saxo_items_url, params: { state: state, code: "authorization-code" }
    end
    item = @user.family.saxo_items.last
    assert_redirected_to accounts_path
    assert_equal "access", item.access_token
    assert_equal "refresh", item.refresh_token
  end

  private
    def connected_item
      Setting.saxo_app_key = "test-key"
      Setting.saxo_app_secret = "test-secret"
      Provider::Saxo.any_instance.stubs(:accounts).returns([
        { "AccountId" => "123", "AccountKey" => "key", "ClientKey" => "client", "Currency" => "EUR", "AccountSubType" => "PEA", "DisplayName" => "Saxo PEA" }
      ])
      @user.family.saxo_items.create!(refresh_token: "refresh")
    end
end
