# frozen_string_literal: true

require "test_helper"

class OpenfeedItemsControllerTest < ActionDispatch::IntegrationTest
  include ActionView::RecordIdentifier

  ISSUER = "https://auth.openfeed.au"
  TOKEN_URL = "#{ISSUER}/token"

  setup do
    sign_in users(:family_admin)
    SyncJob.stubs(:perform_later)

    @item = openfeed_items(:one)
    @item.update!(OpenfeedTestHelper.keys)
    stub_discovery
    stub_pushed_request
  end

  test "creating a connection makes its keys and starts no sync" do
    sign_in users(:empty)
    OpenfeedItem.any_instance.expects(:sync_later).never

    assert_difference "OpenfeedItem.count", 1 do
      post openfeed_items_url, as: :turbo_stream
    end

    item = families(:empty).openfeed_items.sole
    assert_equal I18n.t("openfeed_items.default_connection_name"), item.name
    assert item.app_private_key.present?
    assert item.dpop_private_key.present?
    assert_turbo_stream action: "replace", target: "openfeed-providers-panel"
  end

  test "creating a connection again only shows the one there is" do
    assert_no_difference "OpenfeedItem.count" do
      post openfeed_items_url, as: :turbo_stream
    end

    assert_turbo_stream action: "replace", target: "openfeed-providers-panel"
    assert_select "form[action='#{connect_openfeed_item_path(@item)}']", count: 1
    assert_nil flash[:notice]
  end

  test "creating a connection locks the family" do
    sign_in users(:empty)

    assert_queries_match(/FROM "families".*FOR UPDATE/m, count: 1) do
      post openfeed_items_url, as: :turbo_stream
    end
  end

  test "a connection being deleted does not stop a new one" do
    @item.update!(scheduled_for_deletion: true)

    assert_difference "OpenfeedItem.count", 1 do
      post openfeed_items_url, as: :turbo_stream
    end
  end

  test "the panel shows the public key set and never a private key" do
    sign_in users(:empty)
    item = families(:empty).openfeed_items.create!(name: "openfeed")

    get connect_form_settings_providers_url(provider_key: "openfeed")

    assert_response :success
    assert_includes response.body, JSON.parse(item.public_jwks)["keys"].sole["kid"]
    assert_not_includes CGI.unescapeHTML(response.body), %("d")
    assert_not_includes response.body, "PRIVATE KEY"
  end

  test "Bank sync lists only a signed-in connection as connected" do
    get settings_providers_url
    assert_equal [ @item.id ], @controller.view_assigns["openfeed_items"].map(&:id)

    @item.update!(refresh_token: nil, grant_id: nil)
    get settings_providers_url
    assert_empty @controller.view_assigns["openfeed_items"]
    assert_select "a[href='#{connect_form_settings_providers_path(provider_key: "openfeed")}']"

    get connect_form_settings_providers_url(provider_key: "openfeed")
    assert_select "#openfeed-providers-panel form[action='#{connect_openfeed_item_path(@item)}']", count: 1
  end

  test "a connected connection's panel still has the public key set" do
    get connect_form_settings_providers_url(provider_key: "openfeed")

    assert_select "#openfeed-providers-panel details:not([open]) code", text: /#{JSON.parse(@item.public_jwks)["keys"].sole["kid"]}/
    assert_not_includes CGI.unescapeHTML(response.body), %("d")
    assert_not_includes response.body, "PRIVATE KEY"
  end

  test "the panel offers what the connection needs next" do
    connect_path = connect_openfeed_item_path(@item)
    share_path = share_openfeed_item_path(@item)

    get connect_form_settings_providers_url(provider_key: "openfeed")
    assert_select "form[action='#{share_path}']", count: 1
    assert_select "form[action='#{connect_path}']", text: I18n.t("openfeed_items.panel.reconnect"), count: 1

    @item.update!(status: :requires_update)
    assert_panel_forms connect_path, not_to: share_path
    assert_includes response.body, I18n.t("openfeed_items.panel.sign_in_ended")

    @item.update!(status: :good, grant_id: nil)
    assert_panel_forms connect_path, not_to: share_path

    @item.update!(refresh_token: nil, client_id: nil)
    get connect_form_settings_providers_url(provider_key: "openfeed")
    assert_select "form[action='#{connect_path}']", count: 0
    assert_select "form[action='#{share_path}']", count: 0
  end

  test "a new connection asks only for its keys to be created" do
    sign_in users(:empty)

    get connect_form_settings_providers_url(provider_key: "openfeed")

    assert_select "#openfeed-providers-panel form[action='#{openfeed_items_path}']", count: 1
    assert_select "#openfeed-providers-panel input[type=text]", count: 0
  end

  test "saves the app's ids" do
    @item.update!(app_id: nil, client_id: nil, refresh_token: nil, grant_id: nil)

    patch openfeed_item_url(@item), params: { openfeed_item: { app_id: " a2", client_id: "app-a2 " } }, as: :turbo_stream

    assert_turbo_stream action: "replace", target: "openfeed-providers-panel"
    assert_equal %w[a2 app-a2], @item.reload.values_at(:app_id, :client_id)
  end

  test "a connected connection keeps its app ids" do
    patch openfeed_item_url(@item), params: { openfeed_item: { name: "Renamed", app_id: "", client_id: " " } }

    assert_equal %w[Renamed a1 app-a1], @item.reload.values_at(:name, :app_id, :client_id)
  end

  test "ignores keys and tokens sent in a form" do
    secrets = %i[refresh_token access_token app_private_key dpop_private_key grant_id]

    assert_no_changes -> { @item.reload.values_at(*secrets) } do
      patch openfeed_item_url(@item), params: { openfeed_item: { name: "Renamed", **secrets.index_with("injected") } }
    end
    assert_equal "Renamed", @item.name
  end

  test "sync starts a sync" do
    assert_difference -> { @item.syncs.count }, 1 do
      post sync_openfeed_item_url(@item)
    end
  end

  test "destroy schedules the connection for deletion" do
    delete openfeed_item_url(@item)

    assert_redirected_to accounts_path
    assert @item.reload.scheduled_for_deletion?
  end

  test "connect sends the browser to openfeed" do
    post connect_openfeed_item_url(@item)

    assert_response :see_other
    location = URI.parse(response.location)
    assert_equal "auth.openfeed.au", location.host
    assert_equal({ "client_id" => "app-a1", "request_uri" => "urn:request" }, Rack::Utils.parse_query(location.query))
    assert_equal callback_openfeed_items_url, @pushed["redirect_uri"]
    assert_not @pushed.key?("grant_id")
  end

  test "connect refuses an address outside openfeed" do
    stub_discovery(authorization_endpoint: "https://evil.example/authorize")

    post connect_openfeed_item_url(@item)

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.redirect_blocked"), flash[:alert]
  end

  test "connect needs the app's ids first" do
    @item.update!(client_id: nil)

    post connect_openfeed_item_url(@item)

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.connect.app_ids_required"), flash[:alert]
    assert_not_requested :any, /openfeed\.au/
  end

  test "connect reports a request openfeed refuses" do
    stub_request(:post, "#{ISSUER}/par").to_return(status: 400, body: { error: "invalid_request", error_description: "secret-value" }.to_json)

    post connect_openfeed_item_url(@item)

    assert_redirected_to settings_providers_path
    assert_includes flash[:alert], "invalid_request"
    assert_not_includes flash[:alert], "secret-value"
  end

  test "a member who is not an admin cannot connect" do
    sign_in users(:family_member)

    [
      [ :post, connect_openfeed_item_url(@item) ],
      [ :post, share_openfeed_item_url(@item) ],
      [ :get, callback_openfeed_items_url(code: "c", state: "s", iss: ISSUER) ],
      [ :get, consent_openfeed_items_url(consented: true) ],
      [ :post, openfeed_items_url ],
      [ :patch, openfeed_item_url(@item) ],
      [ :delete, openfeed_item_url(@item) ],
      [ :post, sync_openfeed_item_url(@item) ],
      [ :get, setup_accounts_openfeed_item_url(@item) ],
      [ :get, select_accounts_openfeed_items_url ]
    ].each do |verb, url|
      public_send(verb, url)

      assert_redirected_to accounts_path, "#{verb} #{url}"
      assert_equal I18n.t("shared.require_admin"), flash[:alert], "#{verb} #{url}"
    end
    assert_not_requested :any, /openfeed\.au/
  end

  test "a signed-out visitor is asked to sign in" do
    reset!

    [
      [ :post, connect_openfeed_item_url(@item) ],
      [ :post, share_openfeed_item_url(@item) ],
      [ :get, callback_openfeed_items_url(code: "c", state: "s", iss: ISSUER) ],
      [ :get, consent_openfeed_items_url(consented: true) ]
    ].each do |verb, url|
      public_send(verb, url)

      assert_redirected_to new_session_url, "#{verb} #{url}"
    end
    assert_not_requested :any, /openfeed\.au/
  end

  test "an openfeed error outside sign-in is not reported as one" do
    OpenfeedItem.any_instance.stubs(:sync_later).raises(Provider::Openfeed::Error.new("openfeed answered 500"))

    assert_raises(Provider::Openfeed::Error) { post sync_openfeed_item_url(@item) }
  end

  test "another family's connection cannot be connected" do
    sign_in users(:empty)

    post connect_openfeed_item_url(@item)
    assert_response :not_found

    post share_openfeed_item_url(@item)
    assert_response :not_found
  end

  test "share asks openfeed to replace the grant" do
    post share_openfeed_item_url(@item)

    assert_response :see_other
    assert_equal %w[replace g1], @pushed.values_at("grant_management_action", "grant_id")
  end

  test "share needs a connected connection" do
    @item.update!(grant_id: nil)

    post share_openfeed_item_url(@item)

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.share.not_connected"), flash[:alert]
    assert_not_requested :any, /openfeed\.au/
  end

  test "the callback stores the tokens and starts a sync" do
    @item.update!(status: :requires_update)
    exchange = stub_token(refresh_token: "r2", grant_id: "g2")
    state = start_sign_in

    assert_difference -> { @item.syncs.count }, 1 do
      get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    end

    assert_redirected_to accounts_path
    assert_requested exchange
    assert_equal callback_openfeed_items_url, @exchanged["redirect_uri"]
    assert_equal @pushed["code_challenge"], Base64.urlsafe_encode64(Digest::SHA256.digest(@exchanged["code_verifier"]), padding: false)
    assert_equal %w[new-access r2 g2], @item.reload.values_at(:access_token, :refresh_token, :grant_id)
    assert @item.good?
  end

  test "a finished sign-in asks a running sync for another" do
    running = Sync.create!(syncable: @item, status: "syncing")
    stub_token(grant_id: "g2")
    get callback_openfeed_items_url, params: { code: "c", state: start_sign_in, iss: ISSUER }
    assert running.reload.full_resync_requested?

    running.update!(full_resync_requested: false)
    sign_in_without_grant
    stub_token(grant_id: "g2", grant_type: "refresh_token")
    get consent_openfeed_items_url, params: { consented: "true" }
    assert running.reload.full_resync_requested?
  end

  test "a reply for another sign-in's nonce is refused" do
    stub_token(grant_id: "g2", nonce: "another-nonce")
    state = start_sign_in

    assert_no_changes -> { @item.reload.attributes } do
      get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    end

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.sign_in_failed", message: "openfeed answered another sign-in"), flash[:alert]
    assert_empty @item.syncs
  end

  test "an unreachable openfeed is asked only once when a sign-in returns" do
    state = start_sign_in
    WebMock.reset_executed_requests!
    stub_request(:get, "#{ISSUER}/.well-known/openid-configuration").to_timeout
    Provider::Openfeed::Connection.stubs(:sleep)

    get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }

    assert_redirected_to settings_providers_path
    assert_requested :any, /openfeed/, times: 1
  end

  test "a sign-in is refused when the app's client id changed before it finished" do
    exchange = stub_token(grant_id: "g2") { OpenfeedItem.find(@item.id).update!(client_id: "app-a2") }
    state = start_sign_in

    assert_no_changes -> { @item.reload.values_at(:access_token, :refresh_token, :grant_id) } do
      get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    end

    assert_requested exchange
    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.callback.invalid_callback"), flash[:alert]
    assert_empty @item.syncs
  end

  test "a sign-in without a grant goes on to choose accounts" do
    stub_token(grant_id: nil)
    state = start_sign_in

    assert_no_difference -> { @item.syncs.count } do
      get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    end

    assert_redirected_to "https://app.openfeed.au/grants/disclosure?#{{ appId: "a1", redirectUri: consent_openfeed_items_url }.to_query}"
  end

  test "a sign-in without a grant clears the grant it replaces" do
    sign_in_without_grant

    assert_nil @item.reload.grant_id
    assert_not @item.connected?
  end

  test "a sign-in abandoned before accounts were shared can be taken up again" do
    sign_in_without_grant

    get accounts_url
    assert_select "##{dom_id(@item)} a[href='#{settings_providers_path}']", text: I18n.t("openfeed_items.openfeed_item.update_credentials")

    get connect_form_settings_providers_url(provider_key: "openfeed")
    assert_select "form[action='#{connect_openfeed_item_path(@item)}']", text: I18n.t("openfeed_items.panel.reconnect"), count: 1
  end

  test "rejects a callback with an unknown state" do
    start_sign_in

    assert_no_changes -> { @item.reload.attributes } do
      get callback_openfeed_items_url, params: { code: "c", state: "made-up", iss: ISSUER }
    end

    assert_invalid_callback
  end

  test "a state is consumed once" do
    exchange = stub_token(grant_id: "g2")
    state = start_sign_in
    get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    assert_redirected_to accounts_path

    get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.callback.invalid_callback"), flash[:alert]
    assert_requested exchange, times: 1
  end

  test "keeps only the latest pending sign-ins" do
    pushed = Array.new(6) { start_sign_in && @pushed }
    stub_token(grant_id: "g2", nonce: pushed.second["nonce"])

    get callback_openfeed_items_url, params: { code: "c", state: pushed.first["state"], iss: ISSUER }
    assert_invalid_callback

    get callback_openfeed_items_url, params: { code: "c", state: pushed.second["state"], iss: ISSUER }
    assert_redirected_to accounts_path
  end

  test "rejects a callback from another issuer" do
    [ "https://evil.example", nil ].each do |iss|
      get callback_openfeed_items_url, params: { code: "c", state: start_sign_in, iss: iss }.compact

      assert_invalid_callback
    end
  end

  test "reports a sign-in the user cancelled" do
    state = start_sign_in

    get callback_openfeed_items_url, params: { error: "access_denied", error_description: "made-up text", state: state, iss: ISSUER }

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.callback.cancelled"), flash[:alert]
    assert_not_requested :post, TOKEN_URL

    get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    assert_invalid_callback
  end

  test "reports a code openfeed refuses" do
    stub_request(:post, TOKEN_URL).to_return(status: 400, body: { error: "invalid_grant" }.to_json)
    state = start_sign_in

    assert_difference -> { DebugLogEntry.where(provider_key: "openfeed").count }, 1 do
      get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    end

    assert_redirected_to settings_providers_path
    assert_includes flash[:alert], "invalid_grant"
    assert_equal "test-refresh", @item.reload.refresh_token
  end

  test "a callback with an error is refused even when it carries a code" do
    state = start_sign_in

    get callback_openfeed_items_url, params: { code: "c", error: "server_error", state: state, iss: ISSUER }
    assert_equal I18n.t("openfeed_items.callback.cancelled"), flash[:alert]
    assert_not_requested :post, TOKEN_URL

    get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    assert_invalid_callback
  end

  test "records why openfeed refused, but not a cancellation or free text" do
    entries = DebugLogEntry.where(provider_key: "openfeed").order(:created_at)

    assert_no_difference -> { entries.count } do
      get callback_openfeed_items_url, params: { error: "access_denied" }
    end

    get callback_openfeed_items_url, params: { error: "server_error" }
    get callback_openfeed_items_url, params: { error: "call this number" }
    sign_in_without_grant
    get consent_openfeed_items_url, params: { consented: "false", reason: "expired" }

    assert_equal [ "server_error", nil, "expired" ], entries.map { |entry| entry.metadata["code"] }
    assert_equal I18n.t("openfeed_items.consent.declined"), flash[:alert]
  end

  test "a connection that now belongs to another family is not signed in" do
    stub_token(grant_id: "g2")
    state = start_sign_in
    @item.update!(family: families(:empty))

    assert_no_changes -> { @item.reload.attributes } do
      get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }
    end

    assert_invalid_callback
  end

  test "a connection being deleted is not signed in" do
    state = start_sign_in
    @item.update!(scheduled_for_deletion: true)

    get callback_openfeed_items_url, params: { code: "c", state: state, iss: ISSUER }

    assert_invalid_callback
  end

  test "returning from consent picks up the grant and syncs" do
    sign_in_without_grant
    refresh = stub_token(grant_id: "g2", grant_type: "refresh_token")

    assert_difference -> { @item.syncs.count }, 1 do
      get consent_openfeed_items_url, params: { grantId: "from-the-url", consented: "true" }
    end

    assert_redirected_to accounts_path
    assert_requested refresh
    assert_equal "g2", @item.reload.grant_id
  end

  test "consent that brings no grant leaves the connection unconnected" do
    sign_in_without_grant
    stub_token(grant_id: nil, grant_type: "refresh_token")

    assert_no_difference -> { @item.syncs.count } do
      get consent_openfeed_items_url, params: { grantId: "from-the-url", consented: "true" }
    end

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.consent.no_grant"), flash[:alert]
    assert_not @item.reload.connected?
  end

  test "a sign-in that ended before the return from consent is reported" do
    sign_in_without_grant
    stub_request(:post, TOKEN_URL).to_return(status: 400, body: { error: "invalid_grant" }.to_json)

    assert_no_difference -> { @item.syncs.count } do
      get consent_openfeed_items_url, params: { consented: "true" }
    end

    assert_redirected_to settings_providers_path
    assert_includes flash[:alert], "invalid_grant"
    assert_predicate @item.reload, :requires_update?
  end

  test "declining consent leaves the connection unconnected" do
    sign_in_without_grant
    refresh = stub_token(grant_id: "g2", grant_type: "refresh_token")

    get consent_openfeed_items_url, params: { consented: "false", reason: "declined" }

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.consent.declined"), flash[:alert]
    assert_not_requested refresh
    assert_not @item.reload.connected?
  end

  test "a consent return works once" do
    sign_in_without_grant
    refresh = stub_token(grant_id: "g2", grant_type: "refresh_token")
    get consent_openfeed_items_url, params: { consented: "true" }
    assert_redirected_to accounts_path

    get consent_openfeed_items_url, params: { consented: "true" }

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.consent.invalid_return"), flash[:alert]
    assert_requested refresh, times: 1
  end

  test "consent does nothing for a connection that now belongs to another family" do
    sign_in_without_grant
    refresh = stub_token(grant_id: "g2", grant_type: "refresh_token")
    @item.update!(family: families(:empty))

    get consent_openfeed_items_url, params: { consented: "true" }

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.consent.invalid_return"), flash[:alert]
    assert_not_requested refresh
    assert_nil @item.reload.grant_id
  end

  test "consent only works for a connection that just signed in" do
    get consent_openfeed_items_url, params: { grantId: "g2", consented: "true" }

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.consent.invalid_return"), flash[:alert]
    assert_not_requested :post, TOKEN_URL
  end

  test "consent does nothing once the app's ids are gone" do
    sign_in_without_grant
    @item.update!(client_id: nil)
    refresh = stub_token(grant_id: "g2", grant_type: "refresh_token")

    get consent_openfeed_items_url, params: { consented: "true" }

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("openfeed_items.consent.invalid_return"), flash[:alert]
    assert_not_requested refresh
  end

  test "an ended sign-in while picking accounts shows the kit's error dialog, with the way to reconnect" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).raises(Provider::Openfeed::AuthenticationError.new("sign-in ended", :unauthorized))

    get select_accounts_openfeed_items_url(accountable_type: "Depository", return_to: accounts_path), headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_select "turbo-frame#modal", text: /#{Regexp.escape(I18n.t("openfeed_items.syncer.credentials_invalid"))}/
    assert_select "turbo-frame#modal a[href='#{settings_providers_path}']", text: I18n.t("openfeed_items.api_error.settings_link")
    assert_predicate @item.reload, :requires_update?
  end

  test "an openfeed error in setup is shown beside the accounts already imported" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).raises(Provider::Openfeed::CreditsExhaustedError.new("openfeed answered 402", :credits_exhausted))

    get setup_accounts_openfeed_item_url(@item)

    assert_response :success
    assert_includes response.body, I18n.t("openfeed_items.syncer.credits_exhausted")
    assert_includes response.body, openfeed_accounts(:everyday).name
    assert_not @item.reload.requires_update?
  end

  test "the setup page's breadcrumb names openfeed as openfeed writes it" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).returns([])

    get setup_accounts_openfeed_item_url(@item)

    assert_not_includes response.body, "Openfeed Items"
  end

  test "setup starts each account on the type and subtype its category suggests" do
    term_deposit = @item.openfeed_accounts.create!(account_id: "acc_td", name: "Term deposit", currency: "AUD", account_type: "TERM_DEPOSITS")
    Provider::Openfeed.any_instance.stubs(:list_accounts).returns([])

    get setup_accounts_openfeed_item_url(@item)

    assert_select "input[name='account_types[#{term_deposit.id}]'][value=Depository]"
    assert_select "[data-type=Depository] input[name='account_subtypes[#{term_deposit.id}]'][value=cd]"
    assert_select "input[name='account_types[#{openfeed_accounts(:home_loan).id}]'][value=Loan]"
  end

  test "picking accounts shows each one's bank and history start date" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).returns([
      { "accountId" => "acc_everyday", "displayName" => "Everyday", "providerName" => "ANZ", "productName" => "Access", "maskedNumber" => "xxxx 1234" }
    ])
    openfeed_accounts(:everyday).update!(sync_start_date: Date.new(2026, 1, 2))

    get select_accounts_openfeed_items_url(accountable_type: "Depository")

    assert_select "input[type=checkbox][value=acc_everyday]"
    assert_includes response.body, "ANZ • Access"
    assert_not_includes response.body, "1234"
    assert_select "input[type=date][name='account_extras[acc_everyday][sync_start_date]'][value='2026-01-02']"
  end

  test "a history start date defaults to 90 days ago and stops at today by the connection's calendar" do
    @item.family.update!(timezone: nil)
    Provider::Openfeed.any_instance.stubs(:list_accounts).returns([ { "accountId" => "acc_everyday", "displayName" => "Everyday" } ])

    travel_to Time.utc(2026, 6, 30, 14) do
      get select_accounts_openfeed_items_url(accountable_type: "Depository")
      assert_select "input[type=date][name='account_extras[acc_everyday][sync_start_date]'][value='2026-04-02'][max='2026-07-01']"

      get setup_accounts_openfeed_item_url(@item)
      assert_select "input[type=date][name='account_extras[#{openfeed_accounts(:everyday).id}][sync_start_date]'][value='2026-04-02'][max='2026-07-01']"
    end
  end

  test "the accounts page card can be synced, scheduled, set up and disconnected" do
    get accounts_url

    assert_select "##{dom_id(@item)}" do
      assert_select "form[action='#{openfeed_item_path(@item)}'] input[name=_method][value=delete]"
      assert_select "a[href='#{edit_sync_schedule_path(syncable_type: "OpenfeedItem", syncable_id: @item.id)}']"
      assert_select "a[href='#{setup_accounts_openfeed_item_path(@item)}']"
      assert_select "a[href='#{settings_providers_path}']", count: 0
    end
    assert_select "[action='#{sync_all_accounts_path}'], [href='#{sync_all_accounts_path}']"

    OpenfeedItem.any_instance.expects(:sync_later).once
    post sync_openfeed_item_url(@item)
    assert_redirected_to accounts_path
  end

  test "the accounts page card leads a connection that needs sign-in to the reconnect button" do
    @item.update!(status: :requires_update)

    get accounts_url

    assert_select "##{dom_id(@item)}" do
      assert_select "a[href='#{settings_providers_path}']", text: I18n.t("openfeed_items.openfeed_item.update_credentials")
      assert_select "span", text: I18n.t("openfeed_items.openfeed_item.requires_update")
      assert_select "form[action='#{openfeed_item_path(@item)}'] input[name=_method][value=delete]"
    end
  end

  private
    def stub_discovery(authorization_endpoint: "#{ISSUER}/authorize")
      stub_request(:get, "#{ISSUER}/.well-known/openid-configuration").to_return(
        status: 200,
        body: {
          issuer: ISSUER,
          authorization_endpoint: authorization_endpoint,
          pushed_authorization_request_endpoint: "#{ISSUER}/par",
          token_endpoint: TOKEN_URL
        }.to_json
      )
    end

    def stub_pushed_request
      stub_request(:post, "#{ISSUER}/par").to_return do |request|
        @pushed = Rack::Utils.parse_query(request.body)
        { status: 201, body: { request_uri: "urn:request" }.to_json }
      end
    end

    # The id_token names the pushed nonce unless another is given. A block runs while openfeed answers.
    def stub_token(grant_id:, refresh_token: "r2", grant_type: "authorization_code", nonce: nil)
      body = { access_token: "new-access", token_type: "DPoP", refresh_token: refresh_token, expires_in: 300 }
      body[:authorization_details] = [ { grant_id: grant_id } ] if grant_id

      stub_request(:post, TOKEN_URL).with(body: hash_including(grant_type: grant_type)).to_return do |request|
        @exchanged = Rack::Utils.parse_query(request.body)
        yield if block_given?
        id_token = JWT.encode({ nonce: nonce || @pushed["nonce"] }, nil, "none")
        { status: 200, body: body.merge(id_token: id_token).to_json }
      end
    end

    def start_sign_in
      post connect_openfeed_item_url(@item)
      @pushed.fetch("state")
    end

    def sign_in_without_grant
      stub_token(grant_id: nil)
      get callback_openfeed_items_url, params: { code: "c", state: start_sign_in, iss: ISSUER }
    end

    def assert_invalid_callback
      assert_redirected_to settings_providers_path
      assert_equal I18n.t("openfeed_items.callback.invalid_callback"), flash[:alert]
      assert_not_requested :post, TOKEN_URL
    end

    def assert_panel_forms(path, not_to:)
      get connect_form_settings_providers_url(provider_key: "openfeed")

      assert_response :success
      assert_select "form[action='#{path}'][data-turbo=false], form[action='#{path}'] button[data-turbo=false]", count: 1
      assert_select "form[action='#{not_to}']", count: 0
    end
end
