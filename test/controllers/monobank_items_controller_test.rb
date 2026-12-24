require "test_helper"

class MonobankItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    ensure_tailwind_build
    sign_in users(:family_admin)
    SyncJob.stubs(:perform_later)

    @family = families(:dylan_family)
    @monobank_item = MonobankItem.create!(
      family: @family,
      name: "Main Monobank",
      access_token: "monobank-personal-token"
    )
    @monobank_account = @monobank_item.monobank_accounts.create!(
      name: "Black card ·1234",
      account_id: "acc_1",
      currency: "UAH",
      account_kind: "card",
      account_type: "black",
      raw_payload: { id: "acc_1", kind: "card", type: "black", balance: 0, currencyCode: 980 }
    )
  end

  # The kit sends a new connection to the accounts page, where its first sync shows.
  test "create saves the connection and starts a sync" do
    # The setup-wide stub allows zero calls, so the enqueue is asserted explicitly here:
    # a regression that stops kicking off the first sync would otherwise pass.
    SyncJob.expects(:perform_later).with { |sync| sync.syncable.is_a?(MonobankItem) }.once

    assert_difference "MonobankItem.count", 1 do
      post monobank_items_url, params: {
        monobank_item: { name: "", access_token: "another-token" }
      }
    end

    assert_redirected_to accounts_path

    created = MonobankItem.order(:created_at).last
    assert_equal [ "another-token", I18n.t("monobank_items.default_connection_name"), 1 ], [ created.access_token, created.name, created.syncs.count ]
  end

  test "update keeps the existing token when the field is left blank" do
    patch monobank_item_url(@monobank_item), params: {
      monobank_item: { name: "Renamed", access_token: "" }
    }

    @monobank_item.reload
    assert_equal "Renamed", @monobank_item.name
    assert_equal "monobank-personal-token", @monobank_item.access_token
  end

  # Redirecting back to Bank sync collapses the open connection row.
  test "update from the page re-renders the panel in place" do
    patch monobank_item_url(@monobank_item),
          params: { monobank_item: { name: "Renamed Monobank", access_token: "" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "monobank-providers-panel"
    assert_includes response.body, %(id="monobank-providers-panel")
    assert_equal "Renamed Monobank", @monobank_item.reload.name
  end

  test "update with a new token clears requires_update and syncs" do
    @monobank_item.update!(status: :requires_update)
    MonobankItem.any_instance.stubs(:syncing?).returns(false)
    MonobankItem.any_instance.expects(:sync_later).once

    patch monobank_item_url(@monobank_item), params: { monobank_item: { access_token: "monobank-rotated-token" } }

    @monobank_item.reload
    assert_equal "monobank-rotated-token", @monobank_item.access_token
    assert @monobank_item.good?
  end

  test "an update without a new token leaves requires_update and starts no sync" do
    @monobank_item.update!(status: :requires_update)
    MonobankItem.any_instance.expects(:sync_later).never

    patch monobank_item_url(@monobank_item), params: { monobank_item: { name: "Renamed", access_token: "" } }

    assert @monobank_item.reload.requires_update?
  end

  test "invalid create from the page shows the error in the panel" do
    post monobank_items_url,
         params: { monobank_item: { name: "Second Monobank", access_token: "" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "monobank-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("Access token can't be blank")
  end

  test "setup preselects Monobank's suggested type and subtype, lists by name, and leaves out a skipped account" do
    Provider::Monobank.any_instance.stubs(:get_client_info).returns({ accounts: [], jars: [] })
    jar = @monobank_item.monobank_accounts.create!(name: "Holiday", account_id: "jar_1", currency: "UAH", account_kind: "jar", account_type: "jar")
    other = @monobank_item.monobank_accounts.create!(name: "A new product", account_id: "acc_new", currency: "UAH", account_kind: "card", account_type: "newproduct")
    skipped = @monobank_item.monobank_accounts.create!(name: "Old jar", account_id: "jar_old", currency: "UAH", ignored: true)

    get setup_accounts_monobank_item_url(@monobank_item)

    assert_response :success
    assert_select "input[type=hidden][name='account_types[#{@monobank_account.id}]'][value=Depository]"
    assert_select "input[type=hidden][name='account_subtypes[#{@monobank_account.id}]'][value=checking]"
    assert_select "input[type=hidden][name='account_subtypes[#{jar.id}]'][value=savings]"
    assert_select "input[type=hidden][name='account_types[#{other.id}]'][value=skip]"
    assert_not_includes response.body, skipped.name
    assert_operator response.body.index("A new product"), :<, response.body.index("Black card ·1234")
    assert_operator response.body.index("Black card ·1234"), :<, response.body.index("Holiday")
  end

  test "setup shows each account's type and currency under its name" do
    Provider::Monobank.any_instance.stubs(:get_client_info).returns({ accounts: [], jars: [] })
    eur = @monobank_item.monobank_accounts.create!(name: "Travel", account_id: "acc_eur", currency: "EUR", account_kind: "card", account_type: "black")
    usd = @monobank_item.monobank_accounts.create!(name: "Travel", account_id: "acc_usd", currency: "USD", account_kind: "card", account_type: "black")

    get setup_accounts_monobank_item_url(@monobank_item)

    assert_response :success
    assert_select "h3", text: "Travel", count: 2
    assert_select "h3 + p.text-xs.text-secondary", text: "#{eur.type_label} · EUR", count: 1
    assert_select "h3 + p.text-xs.text-secondary", text: "#{usd.type_label} · USD", count: 1
  end

  test "complete_account_setup creates a savings account for a jar and remembers a skip" do
    jar = @monobank_item.monobank_accounts.create!(
      name: "На тепловізор", account_id: "jar_1", currency: "UAH", account_kind: "jar", account_type: "jar"
    )

    assert_difference [ "Account.count", "AccountProvider.count" ], 1 do
      post complete_account_setup_monobank_item_url(@monobank_item), params: {
        account_types: { jar.id.to_s => "Depository", @monobank_account.id.to_s => "skip" },
        account_subtypes: { jar.id.to_s => "savings" }
      }
    end

    assert_redirected_to accounts_path
    created_account = jar.reload.current_account
    assert_equal [ "Depository", "savings" ], [ created_account.accountable_type, created_account.accountable.subtype ]
    assert @monobank_account.reload.ignored?, "a skipped account stops resurfacing as needing setup"
  end

  test "complete_account_setup with a blank or unsupported type creates nothing and does not remember a skip" do
    [ "", "Investment" ].each do |chosen_type|
      assert_no_difference [ "Account.count", "AccountProvider.count" ] do
        post complete_account_setup_monobank_item_url(@monobank_item), params: { account_types: { @monobank_account.id.to_s => chosen_type } }
      end

      assert_not @monobank_account.reload.ignored?, "#{chosen_type.inspect} must leave the account awaiting setup"
    end
  end

  # Monobank allows one client-info request per minute, so the very first setup screen
  # regularly collides with the sync that just ran. The screen must still offer the
  # accounts already on file instead of blocking on a refresh failure.
  test "setup_accounts still offers the stored accounts when the refresh fails" do
    Provider::Monobank.any_instance.stubs(:get_client_info).raises(Provider::Monobank::Error.new("Monobank is down", failure_code: :server_error))

    get setup_accounts_monobank_item_url(@monobank_item)

    assert_response :success
    assert_select "input[type=hidden][name='account_types[#{@monobank_account.id}]']", 1
    assert_select "button[type=submit][disabled]", false, "the refresh failure must not block setup"
    assert_includes response.body, I18n.t("monobank_items.setup_accounts.api_error")
  end

  test "select_accounts still offers the stored accounts while Monobank asks to wait" do
    Provider::Monobank.any_instance.stubs(:get_client_info).raises(Provider::Monobank::RateLimitError.new("wait", failure_code: :rate_limited))

    get select_accounts_monobank_items_url, params: { monobank_item_id: @monobank_item.id, accountable_type: "Depository" }

    assert_response :success
    assert_select "input[name='account_ids[]'][value=?]", @monobank_account.account_id
  end

  test "select_accounts lists the unlinked cards and jars with their product and currency" do
    Provider::Monobank.any_instance.stubs(:get_client_info).returns(
      accounts: [ { id: "acc_1", type: "black", balance: 0, currencyCode: 980 }, { id: "acc_usd", type: "white", balance: 0, currencyCode: 840 } ],
      jars: [ { id: "jar_1", title: "Holiday", balance: 0, currencyCode: 980 } ]
    )

    get select_accounts_monobank_items_url, params: { monobank_item_id: @monobank_item.id, accountable_type: "Depository", return_to: "/accounts" }

    assert_response :success
    %w[acc_1 acc_usd jar_1].each { |id| assert_select "input[type=checkbox][name='account_ids[]'][value=?]", id }
    assert_select "input[type=hidden][name=return_to][value=?]", "/accounts"
    assert_includes response.body, "Black card · UAH"
    assert_includes response.body, "White card · USD"
    assert_includes response.body, "Jar · UAH"
    assert_includes response.body, "Holiday"
  end

  # Monobank's account list carries card numbers and IBANs, so it goes to the connection's
  # encrypted accounts, never the cache.
  test "the select dialog keeps Monobank's account list out of the cache and stores it with the connection" do
    store = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(store)
    Provider::Monobank.any_instance.stubs(:get_client_info).returns(accounts: [ { id: "acc_new", type: "black", balance: 0, currencyCode: 980 } ], jars: [])
    cache_key = MonobankItem::AccountFlow.cache_key(@monobank_item.family, @monobank_item)

    assert_nil store.read(cache_key)
    assert_difference -> { @monobank_item.monobank_accounts.where(account_id: "acc_new").count }, 1 do
      get select_accounts_monobank_items_url, params: { monobank_item_id: @monobank_item.id, accountable_type: "Depository" }
    end
    assert_response :success
    assert_nil store.read(cache_key)
  end

  test "linking selected Monobank accounts creates them as Monobank suggests" do
    MonobankItem.any_instance.stubs(:sync_later)
    Provider::Monobank.any_instance.stubs(:get_client_info).returns(accounts: [], jars: [ { id: "jar_1", title: "Holiday", balance: 250_000, currencyCode: 980 } ])

    assert_difference [ "Account.count", "AccountProvider.count" ], 1 do
      post link_accounts_monobank_items_url, params: { monobank_item_id: @monobank_item.id, accountable_type: "Depository", account_ids: [ "jar_1" ] }
    end

    account = @monobank_item.monobank_accounts.find_by!(account_id: "jar_1").account
    assert_equal [ "Holiday", 2500, "UAH", "savings" ], [ account.name, account.balance, account.currency, account.accountable.subtype ]
    assert_redirected_to accounts_path
  end

  test "linking after a minute leaves the next client-info request for the first statement sync" do
    @monobank_item.update!(sync_start_date: 1.week.ago.to_date)
    Provider::Monobank.any_instance.expects(:get_client_info).twice.returns(
      clientId: "client", accounts: [ { id: "acc_1", type: "black", balance: 10000, currencyCode: 980 } ], jars: []
    )
    Provider::Monobank.any_instance.stubs(:get_statement).returns([
      { id: "coffee", time: 1.day.ago.to_i, description: "Coffee", hold: false, amount: -1000, operationAmount: -1000, currencyCode: 980 }
    ])
    params = { monobank_item_id: @monobank_item.id, accountable_type: "Depository" }

    get select_accounts_monobank_items_url, params: params
    assert_select "input[name='account_ids[]'][value=acc_1]"

    travel 65.seconds
    post link_accounts_monobank_items_url, params: params.merge(account_ids: [ "acc_1" ])
    assert_redirected_to accounts_path

    travel 2.seconds
    sync = @monobank_item.syncs.order(created_at: :desc).first!
    sync.perform
    sync.reload.children.each(&:perform)
    assert @monobank_account.reload.current_account.entries.exists?(external_id: "monobank_coffee")
  end

  test "an existing account links to the Monobank account chosen by its Monobank id" do
    MonobankItem.any_instance.stubs(:sync_later)
    account = @family.accounts.create!(name: "Manual card", balance: 0, currency: "UAH", accountable: Depository.new)
    Provider::Monobank.any_instance.expects(:get_client_info).once.returns(accounts: [ { id: "acc_1", type: "black", balance: 0, currencyCode: 980 } ], jars: [])

    get select_existing_account_monobank_items_url, params: { monobank_item_id: @monobank_item.id, account_id: account.id }
    assert_select "input[type=radio][name=monobank_account_id][value=acc_1]"

    post link_existing_account_monobank_items_url, params: { monobank_item_id: @monobank_item.id, account_id: account.id, monobank_account_id: "acc_1" }

    assert_equal account, @monobank_account.reload.account
    assert_redirected_to accounts_path
  end

  test "select_accounts rejects unsafe return paths" do
    Provider::Monobank.any_instance.stubs(:get_client_info).returns(accounts: [ { id: "acc_1", type: "black", balance: 0, currencyCode: 980 } ], jars: [])

    unsafe_return_paths.each do |return_to|
      get select_accounts_monobank_items_url, params: {
        monobank_item_id: @monobank_item.id,
        accountable_type: "Depository",
        return_to: return_to
      }

      assert_response :success
      assert_predicate css_select(%(input[name="return_to"])).first["value"].to_s, :blank?, "expected #{return_to.inspect} to be rejected"
    end
  end

  test "sync enqueues a sync for the connection" do
    SyncJob.expects(:perform_later).with { |sync| sync.syncable == @monobank_item }.once

    post sync_monobank_item_url(@monobank_item)

    assert_redirected_to accounts_path
  end

  # Redirecting back to Bank sync would collapse the open connection row.
  test "sync from the panel re-renders the panel in place" do
    post sync_monobank_item_url(@monobank_item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: "monobank-providers-panel"
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert @monobank_item.reload.syncing?
  end

  test "destroy schedules the connection for deletion" do
    DestroyJob.expects(:perform_later).with(@monobank_item).once

    delete monobank_item_url(@monobank_item)

    assert_redirected_to accounts_path
    assert @monobank_item.reload.scheduled_for_deletion?
  end

  include ProviderLinkAuthorizationTests
  provider_link_authorization_tests(
    select_url: :select_existing_account_monobank_items_url,
    link_url: :link_existing_account_monobank_items_url,
    target: ->(owner) {
      @family.accounts.create!(owner: owner, name: "Manual Card", balance: 0, currency: "UAH",
                               accountable: Depository.new)
    },
    provider_account: -> {
      id = SecureRandom.uuid
      @monobank_item.monobank_accounts.create!(id: id, account_id: id, name: "White card", currency: "UAH",
                                               account_kind: "card", account_type: "white")
    },
    provider_param: :monobank_account_id,
    params: -> { { monobank_item_id: @monobank_item.id } },
    prepare: -> {
      accounts = @monobank_item.monobank_accounts.reload.map { |account| { id: account.account_id, kind: "card", type: "white", balance: 0, currencyCode: 980 } }
      Provider::Monobank.any_instance.stubs(:get_accounts).returns(accounts)
    },
    refused_as_missing: "monobank_items"
  )

  test "linking without a usable connection asks for one to be set up" do
    @monobank_item.update_columns(access_token: "")

    get select_accounts_monobank_items_url, params: { monobank_item_id: @monobank_item.id }, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_includes response.body, I18n.t("monobank_items.setup_required.heading")
  end

  test "the card asks for a new token when Monobank rejected the old one" do
    @monobank_item.update!(status: :requires_update)

    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@monobank_item)}" do
      assert_select "a[href=?]", settings_providers_path, text: /#{I18n.t("monobank_items.monobank_item.update_credentials")}/
    end
    assert_includes response.body, I18n.t("monobank_items.monobank_item.requires_update")
  end

  test "the card shows no token prompt while Monobank accepts the token" do
    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@monobank_item)}" do
      assert_select "a", text: /#{I18n.t("monobank_items.monobank_item.update_credentials")}/, count: 0
    end
    assert_not_includes response.body, I18n.t("monobank_items.monobank_item.requires_update")
  end

  test "the accounts page shows the connection's card with its linked accounts" do
    account = @family.accounts.create!(name: "Monobank Everyday", balance: 0, currency: "UAH", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: @monobank_account)

    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@monobank_item)}" do
      assert_select "a", text: /Monobank Everyday/
    end
  end

  test "the settings panel lists the connection with its forms and the rate-limit notice" do
    get settings_providers_url(open: "monobank")

    assert_response :success
    assert_select "#monobank-providers-panel" do
      assert_select "a[href=?]", "https://api.monobank.ua"
      assert_includes response.body, ERB::Util.html_escape(I18n.t("monobank_items.provider_panel.rate_limit_notice"))
      assert_select "form[action=?]", monobank_item_path(@monobank_item)
      assert_select "input[type=password][name='monobank_item[access_token]'][placeholder=?]", I18n.t("monobank_items.provider_panel.keep_access_token_placeholder")
      assert_select "form[action=?] input[type=password][name='monobank_item[access_token]'][placeholder=?]", monobank_items_path, I18n.t("monobank_items.provider_panel.access_token_placeholder")
      assert_select "form[action=?] input[name='monobank_item[name]'][value=?]", monobank_items_path, I18n.t("monobank_items.default_connection_name")
    end
  end

  private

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
        "/ accounts"
      ]
    end
end
