require "test_helper"

class AkahuItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    ensure_tailwind_build
    sign_in users(:family_admin)
    SyncJob.stubs(:perform_later)

    @family = families(:dylan_family)
    @akahu_item = AkahuItem.create!(
      family: @family,
      name: "Main Akahu",
      app_token: "akahu-app-credential",
      user_token: "akahu-user-credential"
    )
    @akahu_account = @akahu_item.akahu_accounts.create!(
      name: "Akahu Checking",
      account_id: "acc_123",
      currency: "NZD"
    )
    @account = accounts(:depository)
  end

  # Redirecting back to Bank sync would collapse the open connection row.
  test "sync from the panel re-renders the panel in place" do
    post sync_akahu_item_url(@akahu_item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: "akahu-providers-panel"
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert @akahu_item.reload.syncing?
  end

  # The Accounts page's Sync button posts here too, without the panel's source.
  test "sync from the Accounts page goes back to it" do
    post sync_akahu_item_url(@akahu_item),
         headers: { "Accept" => "text/vnd.turbo-stream.html, text/html, application/xhtml+xml", "Referer" => accounts_url }

    assert_redirected_to accounts_url
  end

  test "setup preselects Akahu's suggested type and subtype, and leaves out a skipped account" do
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([])
    @akahu_account.update!(account_type: "SAVINGS")
    card = @akahu_item.akahu_accounts.create!(account_id: "acc_card", name: "Visa", currency: "NZD", account_type: "CREDITCARD")
    kiwisaver = @akahu_item.akahu_accounts.create!(account_id: "acc_ks", name: "KiwiSaver", currency: "NZD", account_type: "KIWISAVER")
    other = @akahu_item.akahu_accounts.create!(account_id: "acc_other", name: "Foreign", currency: "NZD", account_type: "FOREIGN")
    skipped = @akahu_item.akahu_accounts.create!(account_id: "acc_skipped", name: "Old Saver", currency: "NZD", ignored: true)

    get setup_accounts_akahu_item_url(@akahu_item)

    assert_response :success
    assert_select "input[type=hidden][name='account_types[#{@akahu_account.id}]'][value=Depository]"
    assert_select "input[type=hidden][name='account_subtypes[#{@akahu_account.id}]'][value=savings]"
    assert_select "input[type=hidden][name='account_types[#{card.id}]'][value=CreditCard]"
    assert_select "input[type=hidden][name='account_types[#{kiwisaver.id}]'][value=Investment]"
    assert_select "input[type=hidden][name='account_types[#{other.id}]'][value=skip]"
    %w[Depository CreditCard Investment Loan].each { |type| assert_select "[role=option][data-value=#{type}]" }
    assert_select "form[action=?]", complete_account_setup_akahu_item_path(@akahu_item)
    assert_not_includes response.body, skipped.name
  end

  test "setup lists the accounts by name" do
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([])
    @akahu_item.akahu_accounts.create!(account_id: "acc_z", name: "Zebra Saver", currency: "NZD", account_type: "SAVINGS")
    @akahu_item.akahu_accounts.create!(account_id: "acc_a", name: "Apple Everyday", currency: "NZD", account_type: "CHECKING")

    get setup_accounts_akahu_item_url(@akahu_item)

    assert_operator response.body.index("Akahu Checking"), :<, response.body.index("Apple Everyday")
    assert_operator response.body.index("Apple Everyday"), :<, response.body.index("Zebra Saver")
  end

  test "setup shows each account's number, currency and type under its name" do
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([])
    @akahu_item.akahu_accounts.create!(account_id: "acc_one", name: "Bills", formatted_account: "xx-xxxx-xxxx001-00", currency: "NZD", account_type: "CHECKING")
    @akahu_item.akahu_accounts.create!(account_id: "acc_two", name: "Bills", formatted_account: "xx-xxxx-xxxx002-00", currency: "NZD", account_type: "SAVINGS")

    get setup_accounts_akahu_item_url(@akahu_item)

    assert_response :success
    assert_select "h3", text: "Bills", count: 2
    assert_select "h3 + p.text-xs.text-secondary", text: "xx-xxxx-xxxx001-00 · NZD · CHECKING", count: 1
    assert_select "h3 + p.text-xs.text-secondary", text: "xx-xxxx-xxxx002-00 · NZD · SAVINGS", count: 1
  end

  test "setup shows a failed account fetch" do
    Provider::Akahu.any_instance.stubs(:get_accounts).raises(Provider::Akahu::AkahuError.new("Akahu is down", :server_error))

    get setup_accounts_akahu_item_url(@akahu_item)

    assert_response :success
    assert_includes response.body, I18n.t("akahu_items.setup_accounts.fetch_failed")
  end

  test "setup hides stored accounts after Akahu rejects the token until a refresh succeeds" do
    @akahu_account.update!(account_type: "SAVINGS", current_balance: 250)
    error = Provider::Akahu::AkahuError.new("Invalid Akahu user token", :unauthorized)
    refreshed = akahu_payload(@akahu_account.account_id, @akahu_account.name, "SAVINGS", current: 300)
    Provider::Akahu.any_instance.stubs(:get_accounts).raises(error).then.returns([ refreshed ])

    get setup_accounts_akahu_item_url(@akahu_item)

    assert_response :success
    assert_includes response.body, I18n.t("akahu_items.setup_accounts.fetch_failed")
    assert_select "input[name='account_types[#{@akahu_account.id}]']", count: 0
    assert_select "form[action=?] button[type=submit][disabled]", complete_account_setup_akahu_item_path(@akahu_item)

    get setup_accounts_akahu_item_url(@akahu_item)

    assert_response :success
    assert_select "input[name='account_types[#{@akahu_account.id}]'][value=Depository]"
    assert_select "form[action=?] button[type=submit]:not([disabled])", complete_account_setup_akahu_item_path(@akahu_item)
    assert_equal 300, @akahu_account.reload.current_balance
  end

  test "complete_account_setup uses Akahu account type suggestion subtype for investment accounts" do
    @akahu_account.update!(account_type: "KIWISAVER")

    assert_difference "Account.count", 1 do
      assert_difference "AccountProvider.count", 1 do
        post complete_account_setup_akahu_item_url(@akahu_item), params: {
          account_types: { @akahu_account.id.to_s => "Investment" }
        }
      end
    end

    assert_redirected_to accounts_path
    created_account = @akahu_account.reload.current_account
    assert_equal [ "Investment", "retirement" ], [ created_account.accountable_type, created_account.accountable.subtype ]
  end

  # On main a skip was not stored, so the next sync asked for the account again.
  test "a skipped account stays out of setup after the next sync" do
    AkahuItem.any_instance.stubs(:sync_later)
    AkahuItem.any_instance.stubs(:import_latest_akahu_data).returns(success: true)
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([])

    assert_no_difference "Account.count" do
      post complete_account_setup_akahu_item_url(@akahu_item), params: { account_types: { @akahu_account.id.to_s => "skip" } }
    end
    @akahu_item.syncer.perform_sync(Sync.create!(syncable: @akahu_item))

    assert_not @akahu_item.reload.pending_account_setup?
    get setup_accounts_akahu_item_url(@akahu_item)
    assert_not_includes response.body, @akahu_account.name
  end

  test "complete account setup hides raw creation errors from users" do
    raw_message = "raw provider failure with akahu-user-credential"
    Account.stubs(:create_and_sync).raises(ActiveRecord::RecordNotSaved.new(raw_message))

    post complete_account_setup_akahu_item_url(@akahu_item), params: {
      account_types: { @akahu_account.id.to_s => "Depository" }
    }

    assert_redirected_to accounts_path
    assert_equal I18n.t("akahu_items.complete_account_setup.creation_failed_count", count: 1), flash[:alert]
    refute_includes flash[:alert], raw_message
  end

  test "select accounts lists the connection's unlinked Akahu accounts with their number, currency and type" do
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([
      akahu_payload("acc_everyday", "Everyday", "CHECKING", formatted_account: "test-acct-0001"),
      akahu_payload("acc_saver", "Rainy Day", "SAVINGS", meta: { payment_details: { account_number: "test-acct-0002" } })
    ])

    get select_accounts_akahu_items_url, params: { akahu_item_id: @akahu_item.id, accountable_type: "Depository", return_to: "/accounts" }

    assert_response :success
    assert_select "input[type=checkbox][name='account_ids[]'][value=acc_everyday]"
    assert_select "input[type=checkbox][name='account_ids[]'][value=acc_saver]"
    assert_select "input[type=hidden][name=accountable_type][value=Depository]"
    assert_select "input[type=hidden][name=return_to][value=?]", "/accounts"
    assert_select "input[type=hidden][name=akahu_item_id][value=?]", @akahu_item.id
    assert_includes response.body, "test-acct-0001 · NZD · CHECKING"
    assert_includes response.body, "test-acct-0002 · NZD · SAVINGS"
    assert_includes response.body, "ANZ - Rainy Day"
  end

  # Akahu's account list carries account numbers and balances, so it is fetched each time, never cached.
  test "the select dialog keeps Akahu's account list out of the cache" do
    store = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(store)
    Provider::Akahu.any_instance.expects(:get_accounts).twice.returns([ akahu_payload("acc_everyday", "Everyday", "CHECKING", formatted_account: "test-acct-0001") ])
    cache_key = AkahuItem::AccountFlow.cache_key(@akahu_item.family, @akahu_item)

    assert_nil store.read(cache_key)
    2.times do
      get select_accounts_akahu_items_url, params: { akahu_item_id: @akahu_item.id, accountable_type: "Depository" }
      assert_response :success
    end
    assert_nil store.read(cache_key)
  end

  test "linking selected Akahu accounts creates them as Akahu suggests" do
    AkahuItem.any_instance.stubs(:sync_later)
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([ akahu_payload("acc_card", "Visa", "CREDITCARD", current: -250) ])

    assert_difference [ "Account.count", "AccountProvider.count" ], 1 do
      post link_accounts_akahu_items_url, params: { akahu_item_id: @akahu_item.id, accountable_type: "CreditCard", account_ids: [ "acc_card" ] }
    end

    account = @akahu_item.akahu_accounts.find_by!(account_id: "acc_card").account
    assert_equal [ "ANZ - Visa", 250, "NZD", "credit_card" ], [ account.name, account.balance, account.currency, account.accountable.subtype ]
    assert_redirected_to accounts_path
  end

  test "link accounts uses requested Akahu connection" do
    AkahuItem.any_instance.stubs(:sync_later)
    second_item = AkahuItem.create!(family: @family, name: "Secondary Akahu", app_token: "akahu-app-credential-2", user_token: "akahu-user-credential-2")
    Provider::Akahu.expects(:new).with(app_token: "akahu-app-credential-2", user_token: "akahu-user-credential-2")
                   .returns(stub(get_accounts: [ akahu_payload("acc_secondary", "Secondary Checking", "CHECKING", current: 42) ]))

    assert_difference [ "Account.count", "AccountProvider.count" ], 1 do
      post link_accounts_akahu_items_url, params: { akahu_item_id: second_item.id, account_ids: [ "acc_secondary" ], accountable_type: "Depository" }
    end

    assert_redirected_to accounts_path
    assert_equal second_item.akahu_accounts.find_by!(account_id: "acc_secondary").id, AccountProvider.order(:created_at).last.provider_id
    assert_nil @akahu_account.reload.current_account
  end

  test "an existing account links to the Akahu account chosen by its Akahu id" do
    AkahuItem.any_instance.stubs(:sync_later)
    account = @family.accounts.create!(name: "Manual Everyday", balance: 0, currency: "NZD", accountable: Depository.new)
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([ akahu_payload("acc_everyday", "Everyday", "CHECKING") ])

    get select_existing_account_akahu_items_url, params: { akahu_item_id: @akahu_item.id, account_id: account.id }
    assert_select "input[type=radio][name=akahu_account_id][value=acc_everyday]"
    assert_select "input[type=hidden][name=akahu_item_id][value=?]", @akahu_item.id

    post link_existing_account_akahu_items_url, params: { akahu_item_id: @akahu_item.id, account_id: account.id, akahu_account_id: "acc_everyday" }

    assert_equal account, @akahu_item.akahu_accounts.find_by!(account_id: "acc_everyday").account
    assert_redirected_to accounts_path
  end

  test "select accounts and select existing account reject unsafe return paths" do
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([ akahu_payload("acc_everyday", "Everyday", "CHECKING") ])

    unsafe_return_paths.each do |return_to|
      get select_accounts_akahu_items_url, params: { akahu_item_id: @akahu_item.id, accountable_type: "Depository", return_to: return_to }
      assert_predicate css_select(%(input[name="return_to"])).first["value"].to_s, :blank?, return_to

      get select_existing_account_akahu_items_url, params: { account_id: @account.id, akahu_item_id: @akahu_item.id, return_to: return_to }
      assert_predicate css_select(%(input[name="return_to"])).first["value"].to_s, :blank?, return_to
    end
  end

  test "select existing account preserves safe local return path" do
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([ akahu_payload("acc_everyday", "Everyday", "CHECKING") ])

    get select_existing_account_akahu_items_url, params: { account_id: @account.id, akahu_item_id: @akahu_item.id, return_to: "/accounts?tab=manual" }

    assert_response :success
    assert_select %(input[name="return_to"][value="/accounts?tab=manual"])
  end

  include ProviderLinkAuthorizationTests
  provider_link_authorization_tests(
    select_url: :select_existing_account_akahu_items_url,
    link_url: :link_existing_account_akahu_items_url,
    target: ->(owner) {
      @family.accounts.create!(owner: owner, name: "Manual Checking", balance: 0, currency: "NZD",
                               accountable: Depository.new)
    },
    provider_account: -> {
      id = SecureRandom.uuid
      @akahu_item.akahu_accounts.create!(id: id, account_id: id, name: "Akahu Checking", currency: "NZD")
    },
    provider_param: :akahu_account_id,
    params: -> { { akahu_item_id: @akahu_item.id } },
    prepare: -> {
      accounts = @akahu_item.akahu_accounts.reload.map { |account| akahu_payload(account.account_id, account.name, "CHECKING") }
      Provider::Akahu.any_instance.stubs(:get_accounts).returns(accounts)
    },
    refused_as_missing: "akahu_items"
  )

  test "linking rejects unsafe return paths" do
    AkahuItem.any_instance.stubs(:sync_later)
    payloads = unsafe_return_paths.each_index.map { |index| akahu_payload("acc_unsafe_#{index}", "Checking #{index}", "CHECKING") }
    Provider::Akahu.any_instance.stubs(:get_accounts).returns(payloads)

    unsafe_return_paths.each_with_index do |return_to, index|
      post link_accounts_akahu_items_url, params: { akahu_item_id: @akahu_item.id, account_ids: [ "acc_unsafe_#{index}" ], accountable_type: "Depository", return_to: return_to }
      assert_redirected_to accounts_path

      account = @family.accounts.create!(name: "Manual Checking #{index}", balance: 0, currency: "NZD", accountable: Depository.new)
      @akahu_item.akahu_accounts.find_by!(account_id: "acc_unsafe_#{index}").account_provider.destroy!
      post link_existing_account_akahu_items_url, params: { account_id: account.id, akahu_item_id: @akahu_item.id, akahu_account_id: "acc_unsafe_#{index}", return_to: return_to }
      assert_redirected_to accounts_path
    end
  end

  test "preload accounts uses requested Akahu connection" do
    second_item = AkahuItem.create!(family: @family, name: "Secondary Akahu", app_token: "akahu-app-credential-2", user_token: "akahu-user-credential-2")
    Provider::Akahu.expects(:new).with(app_token: "akahu-app-credential-2", user_token: "akahu-user-credential-2").returns(stub(get_accounts: []))

    get preload_accounts_akahu_items_url, params: { akahu_item_id: second_item.id }, as: :json

    assert_response :success
    assert_equal false, JSON.parse(response.body)["has_accounts"]
  end

  test "linking without a usable connection asks for one to be set up" do
    @akahu_item.update_columns(user_token: "")

    get select_accounts_akahu_items_url, params: { akahu_item_id: @akahu_item.id }, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_includes response.body, I18n.t("akahu_items.setup_required.heading")
  end

  test "an API failure while listing accounts shows the error dialog" do
    Provider::Akahu.any_instance.stubs(:get_accounts).raises(Provider::Akahu::AkahuError.new("Akahu is down", :server_error))

    get select_accounts_akahu_items_url, params: { akahu_item_id: @akahu_item.id }

    assert_response :success
    assert_not_includes response.body, "Akahu is down"
    assert_includes response.body, I18n.t("provider_items.provider_errors.unavailable")
    assert_includes response.body, I18n.t("akahu_items.api_error.heading")
  end

  test "invalid create from the page shows the error in the panel" do
    post akahu_items_url,
         params: { akahu_item: { app_token: "", user_token: "" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "akahu-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("App token can't be blank")
    assert_includes response.body, ERB::Util.html_escape("User token can't be blank")
  end

  # The kit sends a new connection to the accounts page, where its first sync shows.
  test "create from the page goes to the accounts page and syncs the connection" do
    AkahuItem.any_instance.expects(:sync_later).once

    assert_difference "AkahuItem.count", 1 do
      post akahu_items_url,
           params: { akahu_item: { name: "", app_token: "new-app-credential", user_token: "new-user-credential" } },
           as: :turbo_stream
    end

    assert_redirected_to accounts_path
    assert_equal I18n.t("akahu_items.default_connection_name"), AkahuItem.order(:created_at).last.name
  end

  # Redirecting back to Bank sync collapses the open connection row.
  test "update from the page re-renders the panel in place and keeps blank tokens" do
    patch akahu_item_url(@akahu_item),
          params: { akahu_item: { name: "Renamed Akahu", app_token: "", user_token: "" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "akahu-providers-panel"
    assert_includes response.body, %(id="akahu-providers-panel")
    @akahu_item.reload
    assert_equal [ "Renamed Akahu", "akahu-app-credential", "akahu-user-credential" ], [ @akahu_item.name, @akahu_item.app_token, @akahu_item.user_token ]
  end

  test "update with either new token clears requires_update and syncs" do
    AkahuItem.any_instance.stubs(:syncing?).returns(false)
    AkahuItem.any_instance.expects(:sync_later).twice

    { app_token: "akahu-rotated-app", user_token: "akahu-rotated-user" }.each do |param, value|
      @akahu_item.update!(status: :requires_update)

      patch akahu_item_url(@akahu_item), params: { akahu_item: { param => value } }

      @akahu_item.reload
      assert_equal value, @akahu_item.public_send(param)
      assert @akahu_item.good?, param
    end
  end

  test "an update without a new token leaves requires_update and starts no sync" do
    @akahu_item.update!(status: :requires_update)
    AkahuItem.any_instance.expects(:sync_later).never

    patch akahu_item_url(@akahu_item), params: { akahu_item: { name: "Renamed Akahu", app_token: "", user_token: "" } }

    assert @akahu_item.reload.requires_update?
    assert_equal "Renamed Akahu", @akahu_item.name
  end

  test "the card asks for new tokens when Akahu rejected the old ones" do
    @akahu_item.update!(status: :requires_update)

    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@akahu_item)}" do
      assert_select "a[href=?]", settings_providers_path, text: /#{I18n.t("akahu_items.akahu_item.update_credentials")}/
    end
    assert_includes response.body, I18n.t("akahu_items.akahu_item.requires_update")
  end

  test "the card shows no token prompt while Akahu accepts the tokens" do
    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@akahu_item)}" do
      assert_select "a", text: /#{I18n.t("akahu_items.akahu_item.update_credentials")}/, count: 0
    end
    assert_not_includes response.body, I18n.t("akahu_items.akahu_item.requires_update")
  end

  test "the accounts page shows the connection's card with its linked accounts" do
    account = @family.accounts.create!(name: "Akahu Everyday Spending", balance: 0, currency: "NZD", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: @akahu_account)

    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@akahu_item)}" do
      assert_select "a", text: /Akahu Everyday Spending/
    end
  end

  test "the settings panel lists the connection with its forms" do
    get settings_providers_url(open: "akahu")

    assert_response :success
    assert_select "#akahu-providers-panel" do
      assert_select "a[href=?]", "https://my.akahu.nz/developers"
      [ "step_2", "step_3" ].each { |step| assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.providers.akahu_panel.#{step}")) }
      assert_select "form[action=?]", akahu_item_path(@akahu_item)
      assert_select "input[type=password][name='akahu_item[app_token]'][placeholder=?]", I18n.t("akahu_items.provider_panel.keep_app_token_placeholder")
      assert_select "input[type=password][name='akahu_item[user_token]'][placeholder=?]", I18n.t("akahu_items.provider_panel.keep_user_token_placeholder")
      assert_select "form[action=?] input[type=password][name='akahu_item[app_token]'][placeholder=?]", akahu_items_path, I18n.t("akahu_items.provider_panel.app_token_placeholder")
      assert_select "form[action=?] input[type=password][name='akahu_item[user_token]'][placeholder=?]", akahu_items_path, I18n.t("akahu_items.provider_panel.user_token_placeholder")
      assert_select "form[action=?] input[name='akahu_item[name]'][value=?]", akahu_items_path, I18n.t("akahu_items.default_connection_name")
    end
  end

  private
    def akahu_payload(id, name, account_type, current: 0, **extra)
      { _id: id, name: name, type: account_type, connection: { _id: "conn_anz", name: "ANZ" }, balance: { currency: "NZD", current: current } }.merge(extra)
    end

    def unsafe_return_paths
      [
        "https://evil.example/accounts",
        "http://evil.example/accounts",
        "//evil.example/accounts",
        "\\evil.example/accounts",
        "/\\evil.example/accounts",
        "/%2fevil.example/accounts",
        "/%2Fevil.example/accounts",
        "/%5cevil.example/accounts",
        "/%5Cevil.example/accounts",
        "/\naccounts",
        "/ accounts",
        "   "
      ]
    end
end
