require "test_helper"

class TradeRepublicItemsControllerTest < ActionDispatch::IntegrationTest
  include TradeRepublicSessionTestHelper

  setup do
    sign_in users(:family_admin)
  end

  # Redirecting back to Bank sync would collapse the open connection row. Only
  # this card is replaced, so the other cards keep their state.
  test "sync from the panel re-renders its card in place" do
    item = trade_republic_items(:configured_item)

    post sync_trade_republic_item_url(item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert item.reload.syncing?
  end

  # The Accounts page's Sync button posts here too, without the panel's source.
  test "sync from the Accounts page goes back to it" do
    post sync_trade_republic_item_url(trade_republic_items(:configured_item)),
         headers: { "Accept" => "text/vnd.turbo-stream.html, text/html, application/xhtml+xml", "Referer" => accounts_url }

    assert_redirected_to accounts_url
  end

  test "create rejects a web login without a PIN before persisting the item" do
    assert_no_difference "TradeRepublicItem.count" do
      post trade_republic_items_url, params: {
        trade_republic_item: {
          phone_number: "+491701234567",
          pin: ""
        }
      }
    end

    assert_redirected_to settings_providers_path(anchor: "trade-republic")
    assert_equal I18n.t("trade_republic_items.initiate_login.pin_required"), flash[:alert]
  end

  test "create redisplays the entered phone number after a validation failure" do
    assert_no_difference "TradeRepublicItem.count" do
      post trade_republic_items_url, params: {
        trade_republic_item: {
          phone_number: "+491701234567",
          pin: ""
        }
      }, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
    end

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "trade-republic-providers-panel"
    assert_includes response.body, I18n.t("trade_republic_items.initiate_login.pin_required")
    assert_select "input[name='trade_republic_item[phone_number]'][value='+491701234567']"
  end

  test "create adds a second connection without touching the first" do
    existing_item = trade_republic_items(:configured_item)
    provider = mock
    provider.expects(:initiate_qr_login).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "qr_pending", "pending_login_b64" => "qr-second-pending" }
      )
    )
    provider.stubs(:login_stage).returns("qr_pending")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference "TradeRepublicItem.count", 1 do
      post trade_republic_items_url, params: {
        login_method: "qr",
        trade_republic_item: { currency: "EUR" }
      }, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
    end

    assert_response :success
    new_item = families(:dylan_family).trade_republic_items.order(:created_at).last
    assert_equal "qr-second-pending", new_item.pending_login_state
    assert_includes response.body, existing_item.name
    assert_includes response.body, new_item.name
    assert_equal existing_item.session_blob, existing_item.reload.session_blob
  end

  test "a connection whose session ended is not synced" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)

    assert_no_difference "Sync.count" do
      post sync_trade_republic_item_url(item), headers: { "Referer" => accounts_url }
    end

    assert_redirected_to accounts_url
  end

  test "sync from the panel says nothing started for a connection whose session ended" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)

    post sync_trade_republic_item_url(item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_not_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert_select "form[action='#{sync_trade_republic_item_path(item, source: "panel")}'] button[disabled]"
  end

  test "Trade Republic PIN is filtered from logs" do
    parameter_filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered_params = parameter_filter.filter(
      trade_republic_item: {
        pin: "1234",
        shipping: "express"
      }
    )

    assert_equal "[FILTERED]", filtered_params.dig(:trade_republic_item, :pin)
    assert_equal "express", filtered_params.dig(:trade_republic_item, :shipping)
  end

  test "update rejects a changed phone number without a PIN" do
    item = trade_republic_items(:configured_item)
    original_phone_number = item.phone_number
    original_session_blob = item.session_blob

    patch trade_republic_item_url(item), params: {
      trade_republic_item: {
        phone_number: "+491709999999",
        pin: ""
      }
    }

    assert_redirected_to settings_providers_path(anchor: "trade-republic")
    assert_equal I18n.t("trade_republic_items.update.pin_required"), flash[:alert]
    item.reload
    assert_equal original_phone_number, item.phone_number
    assert_equal original_session_blob, item.session_blob
  end

  test "update keeps the phone number when it is left blank" do
    item = trade_republic_items(:requires_update_item)
    provider = mock
    provider.expects(:initiate_login).returns(
      Provider::TradeRepublicClient::Result.new(data: { "status" => "verification_required", "pending_login_b64" => "pending" })
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    patch trade_republic_item_url(item), params: { trade_republic_item: { phone_number: "", pin: "1234" } }

    assert_equal "+491709876543", item.reload.phone_number
  end

  test "initiate login does not destroy a working session when the PIN is missing" do
    item = trade_republic_items(:configured_item)
    original_session_blob = item.session_blob

    post initiate_login_trade_republic_item_url(item)

    assert_redirected_to settings_providers_path(anchor: "trade-republic")
    assert_equal I18n.t("trade_republic_items.initiate_login.pin_required"), flash[:alert]
    item.reload
    assert_equal original_session_blob, item.session_blob
    assert_predicate item, :good?
  end

  test "initiate login clears an expired pending state when the PIN is missing" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "expired-state")

    post initiate_login_trade_republic_item_url(item)

    assert_redirected_to settings_providers_path(anchor: "trade-republic")
    assert_equal I18n.t("trade_republic_items.initiate_login.pin_required"), flash[:alert]
    item.reload
    assert_nil item.pending_login_state
    assert_predicate item, :requires_update?
  end

  test "complete account setup creates and links the selected account" do
    item = trade_republic_items(:configured_item)
    provider_account = trade_republic_accounts(:main_account)

    assert_difference "Account.count", 1 do
      assert_difference "AccountProvider.count", 1 do
        post complete_account_setup_trade_republic_item_url(item), params: {
          account_ids: [ provider_account.id ]
        }
      end
    end

    assert_redirected_to accounts_path
    provider_account.reload
    assert_not_nil provider_account.current_account
  end

  test "complete account setup after the session ended leaves the sync for the next login" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)

    assert_no_difference "Sync.count" do
      post complete_account_setup_trade_republic_item_url(item), params: { account_ids: [ trade_republic_accounts(:main_account).id ] }
    end

    assert_not_nil trade_republic_accounts(:main_account).reload.current_account
  end

  test "linking an existing account after the session ended leaves the sync for the next login" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    account = families(:dylan_family).accounts.create!(name: "Manual brokerage", balance: 0, currency: "EUR", accountable: Investment.new)

    assert_no_difference "Sync.count" do
      post link_existing_account_trade_republic_items_url, params: { account_id: account.id, trade_republic_account_id: trade_republic_accounts(:main_account).id }
    end

    assert_equal account, trade_republic_accounts(:main_account).reload.current_account
  end

  test "opening account setup after the session ended starts no sync" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    item.trade_republic_accounts.destroy_all

    assert_no_difference "Sync.count" do
      get setup_accounts_trade_republic_item_url(item)
    end
  end

  test "complete account setup creates a Crypto exchange account for the Crypto account" do
    item = trade_republic_items(:configured_item)
    provider_account = item.trade_republic_accounts.create!(
      name: "Trade Republic Crypto", kind: "crypto", trade_republic_account_id: "crypto:DE1", currency: "EUR"
    )

    post complete_account_setup_trade_republic_item_url(item), params: { account_ids: [ provider_account.id ] }

    account = provider_account.reload.current_account
    assert_equal "Crypto", account.accountable_type
    assert_equal "exchange", account.accountable.subtype
  end

  test "complete account setup rolls back an account when linking fails" do
    item = trade_republic_items(:configured_item)
    provider_account = trade_republic_accounts(:main_account)
    TradeRepublicAccount.any_instance.stubs(:ensure_account_provider!).returns(nil)

    assert_no_difference "Account.count" do
      assert_no_difference "AccountProvider.count" do
        post complete_account_setup_trade_republic_item_url(item), params: {
          account_ids: [ provider_account.id ]
        }
      end
    end

    assert_redirected_to setup_accounts_trade_republic_item_path(item)
    assert_equal I18n.t("trade_republic_items.complete_account_setup.partial_failure", count: 1), flash[:alert]
  end

  test "link_existing_account rejects an account already connected to another provider" do
    item = trade_republic_items(:no_session_item)
    trade_republic_account = trade_republic_accounts(:pending_setup_account)
    account = accounts(:connected)
    account.reload
    assert_not_nil account.plaid_account_id

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_trade_republic_items_url, params: {
        account_id: account.id,
        trade_republic_account_id: trade_republic_account.id
      }
    end

    assert_redirected_to account_path(account)
    assert_equal I18n.t("trade_republic_items.link_existing_account.only_manual_investment"), flash[:alert]
    trade_republic_account.reload
    assert_nil trade_republic_account.current_account
    assert_equal item, trade_republic_account.trade_republic_item
  end

  test "link_existing_account links the Crypto account only to a Crypto exchange account" do
    item = trade_republic_items(:configured_item)
    crypto_provider = item.trade_republic_accounts.create!(
      name: "Trade Republic Crypto", kind: "crypto", trade_republic_account_id: "crypto:DE1", currency: "EUR"
    )
    family = item.family
    wallet = family.accounts.create!(name: "Wallet", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "wallet"))
    exchange = family.accounts.create!(name: "Exchange", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))
    TradeRepublicAccount::Processor.any_instance.stubs(:process)

    post link_existing_account_trade_republic_items_url, params: { account_id: wallet.id, trade_republic_account_id: crypto_provider.id }
    assert_nil crypto_provider.reload.current_account

    post link_existing_account_trade_republic_items_url, params: { account_id: exchange.id, trade_republic_account_id: crypto_provider.id }
    assert_equal exchange, crypto_provider.reload.current_account
  end

  test "account setup offers only matching manual accounts for linking" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.create!(
      name: "Trade Republic Crypto", kind: "crypto", trade_republic_account_id: "crypto:DE1", currency: "EUR"
    )
    item.family.accounts.create!(name: "Cold Wallet", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "wallet"))
    item.family.accounts.create!(name: "Crypto Exchange", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))

    get setup_accounts_trade_republic_item_url(item)

    assert_response :success
    options = css_select("select[name='account_id'] option").map(&:text)
    assert options.any? { |option| option.start_with?("Crypto Exchange") }
    assert_not options.any? { |option| option.start_with?("Cold Wallet") }
  end

  test "link_existing_account does not link the portfolio to a Crypto account" do
    item = trade_republic_items(:configured_item)
    portfolio = trade_republic_accounts(:main_account)
    exchange = item.family.accounts.create!(name: "Exchange", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_trade_republic_items_url, params: { account_id: exchange.id, trade_republic_account_id: portfolio.id }
    end
    assert_equal I18n.t("trade_republic_items.link_existing_account.only_manual_investment"), flash[:alert]
  end

  test "successful QR polling can complete without a phone number" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    item.update!(pending_login_state: "qr-pending")
    provider = mock
    provider.expects(:poll_qr_login).with(pending_login_b64: "qr-pending").returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "confirmed", "session_txt" => "qr-session" }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    TradeRepublicItem.any_instance.stubs(:syncing?).returns(true)

    post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }

    assert_response :success
    item.reload
    assert_predicate item, :good?
    assert_predicate item, :session_configured?
    assert_nil item.pending_login_state
    assert_nil item.phone_number
  end

  test "QR polling exposes transient provider failures as retryable" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    item.update!(pending_login_state: "qr-pending")
    provider = mock
    provider.expects(:poll_qr_login).with(pending_login_b64: "qr-pending").raises(
      Provider::TradeRepublicClient::Timeout,
      "Trade Republic WebSocket timed out"
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }

    assert_response :service_unavailable
    assert_equal true, JSON.parse(response.body).fetch("retryable")
    assert_equal "qr-pending", item.reload.pending_login_state
  end

  test "QR polling persists pending state from retryable provider failure" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    item.update!(pending_login_state: "qr-pending")
    provider = mock
    error = Provider::TradeRepublicClient::TransientProviderError.new("Trade Republic login failed")
    error.define_singleton_method(:pending_login_b64) { "qr-pending-with-process" }
    provider.expects(:poll_qr_login).with(pending_login_b64: "qr-pending").raises(error)
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }

    assert_response :service_unavailable
    assert_equal true, JSON.parse(response.body).fetch("retryable")
    assert_equal "qr-pending-with-process", item.reload.pending_login_state
  end

  test "QR polling records retryable provider failures for support" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    item.update!(pending_login_state: "qr-pending")
    provider = mock
    provider.expects(:poll_qr_login).raises(Provider::TradeRepublicClient::RateLimited, "Slow down")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(source: "trade_republic", level: "info").count }, 1 do
      post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }
    end

    assert_response :too_many_requests
    entry = DebugLogEntry.where(source: "trade_republic").order(:created_at).last
    assert_equal families(:dylan_family), entry.family
    assert_includes entry.message, "RateLimited"
  end

  test "QR polling does not log provider response content from malformed responses" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    item.update!(pending_login_state: "qr-pending")
    provider = mock
    provider.expects(:poll_qr_login).raises(
      Provider::TradeRepublicClient::MalformedResponse,
      "Trade Republic returned invalid JSON: unexpected token at '<html>secret-body</html>'"
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(source: "trade_republic", level: "warn").count }, 1 do
      post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }
    end

    entry = DebugLogEntry.where(source: "trade_republic").order(:created_at).last
    assert_includes entry.message, "MalformedResponse"
    assert_not_includes entry.message, "secret-body"
  end

  test "QR polling does not restore a login cancelled while a retryable poll was in flight" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    item.update!(pending_login_state: "qr-pending")
    error = Provider::TradeRepublicClient::TransientProviderError.new("Trade Republic login failed")
    error.define_singleton_method(:pending_login_b64) { "qr-pending-with-process" }
    provider = Object.new
    provider.define_singleton_method(:poll_qr_login) do |pending_login_b64:|
      TradeRepublicItem.find(item.id).update!(pending_login_state: nil)
      raise error
    end
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }

    assert_response :service_unavailable
    assert_nil item.reload.pending_login_state
  end

  test "expired QR poll does not clear a newer QR login" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    item.update!(pending_login_state: "qr-pending")
    provider = Object.new
    provider.define_singleton_method(:poll_qr_login) do |pending_login_b64:|
      TradeRepublicItem.find(item.id).update!(pending_login_state: "qr-pending-new")
      raise Provider::TradeRepublicClient::LoginExpired, "Trade Republic login expired"
    end
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }

    assert_response :conflict
    assert_equal "qr-pending-new", item.reload.pending_login_state
  end

  test "QR polling does not connect a login cancelled while the poll was in flight" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    item.update!(pending_login_state: "qr-pending")
    provider = Object.new
    provider.define_singleton_method(:poll_qr_login) do |pending_login_b64:|
      TradeRepublicItem.find(item.id).update!(pending_login_state: nil)
      Provider::TradeRepublicClient::Result.new(data: { "status" => "confirmed", "session_txt" => "qr-session" })
    end
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }

    assert_response :conflict
    assert_equal false, JSON.parse(response.body).fetch("retryable")
    item.reload
    assert_predicate item, :requires_update?
    assert_not item.session_configured?
    assert_nil item.pending_login_state
  end

  test "successful web login renders a dialog button that closes the modal" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "pending-login")
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: "pending-login").returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "confirmed", "session_txt" => "session" }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    TradeRepublicItem.any_instance.stubs(:syncing?).returns(true)

    post poll_login_trade_republic_item_url(item), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, 'data-action="DS--dialog#close"'
    assert_includes response.body, I18n.t("settings.providers.trade_republic_panel.connection_success.close")
  end

  test "pending push login poll stores the new state without re-rendering the card" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "pending-login")
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: "pending-login").returns(
      Provider::TradeRepublicClient::Result.new(data: { "status" => "pending", "pending_login_b64" => "pending-login-2" })
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: login_poller_headers

    assert_response :no_content
    assert_empty response.body
    assert_equal "pending-login-2", item.reload.pending_login_state
  end

  test "manual push login status check re-renders only that connection's card while pending" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "pending-login")
    provider = mock
    provider.expects(:complete_login).returns(
      Provider::TradeRepublicClient::Result.new(data: { "status" => "pending" })
    )
    provider.stubs(:login_stage).returns("waiting_for_approval")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    card_id = TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_includes response.body, %(target="#{card_id}")
    assert_not_includes response.body, %(target="trade-republic-providers-panel")
    assert_equal "pending-login", item.reload.pending_login_state
  end

  test "manual push login status check shows a rate limit on the card" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "pending-login")
    provider = mock
    provider.expects(:complete_login).raises(Provider::TradeRepublicClient::RateLimited, "slow down")
    provider.stubs(:login_stage).returns("waiting_for_approval")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, "slow down"
    assert_equal "pending-login", item.reload.pending_login_state
  end

  test "expired push login replaces only that connection's card" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "pending-login")
    provider = mock
    provider.expects(:complete_login).raises(Provider::TradeRepublicClient::LoginExpired, "expired")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    card_id = TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_includes response.body, %(target="#{card_id}")
    assert_not_includes response.body, %(target="trade-republic-providers-panel")
    assert_not_includes response.body, trade_republic_items(:configured_item).name
    assert_nil item.reload.pending_login_state
  end

  test "retryable push login poll failures keep the login pending for the poller's backoff" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "pending-login")
    provider = mock
    provider.expects(:complete_login).twice
      .raises(Provider::TradeRepublicClient::RateLimited, "slow down")
      .then.raises(Provider::TradeRepublicClient::TransientProviderError, "unavailable")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(source: "trade_republic", level: "info").count }, 2 do
      post poll_login_trade_republic_item_url(item), headers: login_poller_headers
      assert_response :too_many_requests

      post poll_login_trade_republic_item_url(item), headers: login_poller_headers
      assert_response :service_unavailable
    end

    assert_empty response.body
    assert_equal "pending-login", item.reload.pending_login_state
  end

  test "fatal push login poll failure stops polling and shows the error" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "pending-login")
    provider = mock
    provider.expects(:complete_login).raises(Provider::TradeRepublicClient::InvalidChallenge, "Login state is invalid")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(source: "trade_republic", level: "warn").count }, 1 do
      post poll_login_trade_republic_item_url(item), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
    end

    assert_response :success
    assert_includes response.body, "Login state is invalid"
    assert_not_includes response.body, 'data-controller="trade-republic-login"'
    assert_nil item.reload.pending_login_state
  end

  test "fatal push login poll failure keeps a newer login started meanwhile" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "old-login")
    provider = mock
    # A new login replaces the state while the old poll waits on the provider.
    provider.expects(:complete_login).with do |pending_login_b64:|
      TradeRepublicItem.where(id: item.id).update_all(pending_login_state: "new-login")
      pending_login_b64 == "old-login"
    end.raises(Provider::TradeRepublicClient::InvalidChallenge, "Login state is invalid")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: login_poller_headers

    assert_response :no_content
    assert_equal "new-login", item.reload.pending_login_state
  end

  test "completed push login from an old poll keeps a newer login started meanwhile" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "old-login")
    provider = mock
    provider.expects(:complete_login).with do |pending_login_b64:|
      TradeRepublicItem.where(id: item.id).update_all(pending_login_state: "new-login")
      pending_login_b64 == "old-login"
    end.returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "old-session", "account" => { "brokerage_account_id" => "DE9999" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: login_poller_headers

    assert_response :no_content
    item.reload
    assert_equal "new-login", item.pending_login_state
    assert_not_equal "old-session", item.session_blob
  end

  test "duplicate push login from an old poll keeps a newer login started meanwhile" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: "old-login"
    )
    provider = mock
    provider.expects(:complete_login).with do |pending_login_b64:|
      TradeRepublicItem.where(id: item.id).update_all(pending_login_state: "new-login")
      pending_login_b64 == "old-login"
    end.returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "duplicate-session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: login_poller_headers

    assert_response :no_content
    item.reload
    assert_equal "new-login", item.pending_login_state
    assert_not_predicate item, :scheduled_for_deletion?
  end

  test "push login for an account already connected by another item is discarded" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: "pending-login"
    )
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: "pending-login").returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "duplicate-session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, %(target="trade-republic-providers-panel")
    assert_includes response.body, I18n.t("trade_republic_items.duplicate_connection")
    item.reload
    assert_predicate item, :scheduled_for_deletion?
    assert_not item.session_configured?
    assert_nil item.pending_login_state
  end

  test "QR login for an account already connected by another item is discarded" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: "qr-pending"
    )
    provider = mock
    provider.expects(:poll_qr_login).with(pending_login_b64: "qr-pending").returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "duplicate-session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }

    assert_response :success
    assert_equal "duplicate_connection", JSON.parse(response.body).fetch("status")
    assert_equal I18n.t("trade_republic_items.duplicate_connection"), flash[:alert]
    item.reload
    assert_predicate item, :scheduled_for_deletion?
    assert_not item.session_configured?
    assert_predicate trade_republic_items(:configured_item).reload, :session_configured?
  end

  test "a login for an account another item already claimed before its first sync is treated as a duplicate" do
    other_item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "not-yet-synced", brokerage_account_id: "DE9999"
    )
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: "pending-login"
    )
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: "pending-login").returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "duplicate-session", "account" => { "brokerage_account_id" => "DE9999" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, I18n.t("trade_republic_items.duplicate_connection")
    item.reload
    assert_predicate item, :scheduled_for_deletion?
    assert_nil item.brokerage_account_id
    assert_equal "DE9999", other_item.reload.brokerage_account_id
  end

  test "a race lost against a concurrent login for the same account is handled as a duplicate, not a server error" do
    # A real row for the account the concurrent winner just claimed, so the
    # unique index -- not a stub -- is what rejects this item's write below.
    families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "winner", brokerage_account_id: "DE1234"
    )
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: "pending-login"
    )
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: "pending-login").returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    # Force the early check to miss it, as a genuinely concurrent request
    # would (the winner's row exists, but not yet at the moment this request
    # checked) -- only the unique index catches it from here.
    TradeRepublicItemsController.any_instance.stubs(:duplicate_connection?).returns(false)

    post poll_login_trade_republic_item_url(item), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, I18n.t("trade_republic_items.duplicate_connection")
    item.reload
    assert_predicate item, :scheduled_for_deletion?
    assert_nil item.brokerage_account_id
  end

  test "reconnecting an item to its own account is not treated as a duplicate" do
    item = trade_republic_items(:configured_item)
    item.update!(pending_login_state: "qr-pending", status: :requires_update)
    provider = mock
    provider.expects(:poll_qr_login).with(pending_login_b64: "qr-pending").returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "fresh-session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    TradeRepublicItem.any_instance.stubs(:syncing?).returns(true)

    post poll_qr_login_trade_republic_item_url(item), headers: { "ACCEPT" => "application/json" }

    assert_response :success
    item.reload
    assert_predicate item, :good?
    assert_equal "fresh-session", item.session_blob
    assert_not item.scheduled_for_deletion?
  end

  test "select accounts leaves the Add Account modal for Settings at the top level" do
    families(:dylan_family).trade_republic_items.update_all(scheduled_for_deletion: true)

    get select_accounts_trade_republic_items_url, headers: { "Turbo-Frame" => "modal" }

    # A redirect would be followed inside the frame and the flash lost.
    assert_response :success
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", settings_providers_path
    assert_equal I18n.t("trade_republic_items.select_accounts.not_configured"), flash[:alert]
  end

  test "connect joint account creates a connection that shares the session" do
    parent = trade_republic_items(:configured_item)
    provider = mock
    provider.expects(:joint_subject_ids).with(session_txt: parent.session_blob).returns([ "CUSTOMER-JOINT" ])
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    TradeRepublicItem.any_instance.expects(:sync_later).once

    assert_difference "TradeRepublicItem.count", 1 do
      post connect_joint_account_trade_republic_item_url(parent)
    end

    joint = parent.subject_items.sole
    assert_equal "CUSTOMER-JOINT", joint.subject_id
    assert_equal parent.session_blob, joint.session_blob
    assert_equal parent.family, joint.family
    assert_redirected_to settings_providers_path(anchor: "trade-republic")
  end

  test "connect joint account skips joint accounts that are already connected" do
    parent = trade_republic_items(:configured_item)
    parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                 subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)
    provider = mock
    provider.stubs(:joint_subject_ids).returns([ "CUSTOMER-JOINT" ])
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_no_difference "TradeRepublicItem.count" do
      post connect_joint_account_trade_republic_item_url(parent)
    end

    assert_equal I18n.t("trade_republic_items.connect_joint_account.none_found"), flash[:alert]
  end

  test "connect joint account asks to log in again when the session ended" do
    parent = trade_republic_items(:configured_item)
    provider = mock
    provider.stubs(:joint_subject_ids).raises(Provider::TradeRepublicClient::AuthenticationRequired, "expired")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_no_difference "TradeRepublicItem.count" do
      post connect_joint_account_trade_republic_item_url(parent)
    end

    assert_equal I18n.t("trade_republic_items.connect_joint_account.login_required"), flash[:alert]
  end

  test "connect joint account is admin only" do
    sign_in users(:family_member)

    assert_no_difference "TradeRepublicItem.count" do
      post connect_joint_account_trade_republic_item_url(trade_republic_items(:configured_item))
    end

    assert_response :redirect
  end

  test "a disconnect whose deletion is not accepted keeps every link" do
    parent, joint, links = linked_parent_and_joint
    DestroyJob.expects(:perform_later).once.returns(false)

    delete trade_republic_item_url(parent)

    assert_equal I18n.t("trade_republic_items.destroy.unlink_failed"), flash[:alert]
    assert_equal links.size, AccountProvider.where(id: links.map(&:id)).count
    assert_not parent.reload.scheduled_for_deletion?
    assert_not joint.reload.scheduled_for_deletion?
  end

  test "a disconnect that cannot queue the main connection queues no joint account" do
    parent, joint, links = linked_parent_and_joint
    DestroyJob.expects(:perform_later).with { |item| item.id == joint.id }.never
    DestroyJob.expects(:perform_later).with { |item| item.id == parent.id }.raises(StandardError, "queue down")

    assert_raises(StandardError) { delete trade_republic_item_url(parent) }

    assert_equal links.size, AccountProvider.where(id: links.map(&:id)).count
    assert_not parent.reload.scheduled_for_deletion?
    assert_not joint.reload.scheduled_for_deletion?
  end

  test "a disconnect detaches the joint accounts right away" do
    parent, joint, links = linked_parent_and_joint

    delete trade_republic_item_url(parent)

    assert_empty AccountProvider.where(id: links.map(&:id))
    assert parent.reload.scheduled_for_deletion?
    assert joint.reload.scheduled_for_deletion?
  end

  test "disconnecting a connection also removes its joint accounts" do
    parent = trade_republic_items(:configured_item)
    joint = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                         subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)

    delete trade_republic_item_url(parent)

    assert joint.reload.scheduled_for_deletion?
    assert parent.reload.scheduled_for_deletion?
  end

  test "account setup offers and creates the joint account together with the others" do
    parent = trade_republic_items(:configured_item)
    joint = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                         subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)
    joint_cash = joint.trade_republic_accounts.create!(kind: "cash", trade_republic_account_id: "JOINT-CASH",
                                                       name: "Joint Cash", currency: "EUR")

    get setup_accounts_trade_republic_item_url(parent)

    assert_select "input[name='account_ids[]'][value='#{joint_cash.id}']"

    assert_difference "Account.count", 1 do
      post complete_account_setup_trade_republic_item_url(parent), params: { account_ids: [ joint_cash.id ] }
    end

    assert joint_cash.reload.current_account.present?
  end

  test "the accounts page keeps offering the joint account lookup for a main connection" do
    parent = trade_republic_items(:configured_item)
    joint = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                         subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)

    get accounts_url

    assert_select "form[action='#{connect_joint_account_trade_republic_item_path(parent)}']"
    assert_select "form[action='#{connect_joint_account_trade_republic_item_path(joint)}']", count: 0
  end

  test "connect joint account restores only the disconnected one of several" do
    parent = trade_republic_items(:configured_item)
    kept = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                        subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)
    removed = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                           subject_id: "CUSTOMER-SECOND", session_blob: parent.session_blob)
    removed.update!(scheduled_for_deletion: true)
    provider = mock
    provider.stubs(:joint_subject_ids).returns([ "CUSTOMER-JOINT", "CUSTOMER-SECOND" ])
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference "TradeRepublicItem.count", 1 do
      post connect_joint_account_trade_republic_item_url(parent)
    end

    assert_equal [ kept.subject_id, removed.subject_id ].sort, parent.subject_items.active.pluck(:subject_id).sort
  end

  test "a joint account cannot log in on its own" do
    parent = trade_republic_items(:configured_item)
    joint = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                         subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)
    TradeRepublicItem.any_instance.expects(:trade_republic_provider).never
    message = I18n.t("settings.providers.trade_republic_panel.joint_account_notice")

    [ :initiate_qr_login, :poll_qr_login ].each do |action|
      post public_send("#{action}_trade_republic_item_url", joint), headers: { "ACCEPT" => "application/json" }

      assert_response :unprocessable_entity
      assert_equal message, response.parsed_body["error"]
    end

    [ :initiate_login, :complete_login, :poll_login, :cancel_qr_login ].each do |action|
      post public_send("#{action}_trade_republic_item_url", joint)

      assert_redirected_to settings_providers_path(anchor: "trade-republic")
      assert_equal message, flash[:alert]
    end

    patch trade_republic_item_url(joint), params: { trade_republic_item: { pin: "1234" } }
    assert_equal message, flash[:alert]

    assert_equal parent.session_blob, joint.reload.session_blob
    assert joint.good?
  end

  test "an expired joint account points to the main connection instead of offering a login" do
    parent = trade_republic_items(:configured_item)
    parent.update!(session_blob: trade_republic_session_blob(expires_at: 1.minute.ago))
    joint = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                         subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)
    assert joint.needs_login?

    get accounts_url

    assert_select "[data-trade-republic-qr-initiate-url-value='#{initiate_qr_login_trade_republic_item_path(parent)}']"
    assert_select "[data-trade-republic-qr-initiate-url-value='#{initiate_qr_login_trade_republic_item_path(joint)}']", count: 0
    assert_includes response.body, I18n.t("settings.providers.trade_republic_panel.joint_account_notice")
  end

  test "the first account setup waits until the sync has finished" do
    item = trade_republic_items(:configured_item)
    assert item.trade_republic_accounts.any?
    item.syncs.create!

    get setup_accounts_trade_republic_item_url(item)

    assert_select "input[name='account_ids[]']", count: 0
  end

  private
    def linked_parent_and_joint
      parent = trade_republic_items(:configured_item)
      joint = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                           subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)
      joint_cash = joint.trade_republic_accounts.create!(kind: "cash", trade_republic_account_id: "JOINT-CASH",
                                                         name: "Joint Cash", currency: "EUR")
      links = [ trade_republic_accounts(:main_account), joint_cash ].map do |provider_account|
        account = parent.family.accounts.create!(name: provider_account.name, balance: 0, currency: "EUR",
                                                 accountable: Depository.new)
        AccountProvider.create!(account: account, provider: provider_account)
      end
      [ parent, joint, links ]
    end


    def login_poller_headers
      { "ACCEPT" => "text/vnd.turbo-stream.html", "X-Requested-With" => "XMLHttpRequest" }
    end
end
