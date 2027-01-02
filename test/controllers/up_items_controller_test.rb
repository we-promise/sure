require "test_helper"

class UpItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    ensure_tailwind_build
    sign_in users(:family_admin)
    SyncJob.stubs(:perform_later)

    @family = families(:dylan_family)
    @up_item = UpItem.create!(family: @family, name: "Main Up", access_token: "up-personal-token")
  end

  include ProviderLinkAuthorizationTests
  provider_link_authorization_tests(
    select_url: :select_existing_account_up_items_url,
    link_url: :link_existing_account_up_items_url,
    target: ->(owner) {
      @family.accounts.create!(owner: owner, name: "Manual Checking", balance: 0, currency: "AUD",
                               accountable: Depository.create!(subtype: "checking"))
    },
    provider_account: -> {
      id = SecureRandom.uuid
      @up_item.up_accounts.create!(id: id, account_id: id, name: "Up Spending", currency: "AUD")
    },
    provider_param: :up_account_id,
    params: -> { { up_item_id: @up_item.id } },
    prepare: -> {
      accounts = @up_item.up_accounts.reload.map { |account| up_payload(account.account_id, account.name, "TRANSACTIONAL") }
      Provider::Up.any_instance.stubs(:get_accounts).returns(accounts)
    },
    refused_as_missing: "up_items"
  )

  # Redirecting back to Bank sync would collapse the open connection row.
  test "sync from the panel re-renders the panel in place" do
    post sync_up_item_url(@up_item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: "up-providers-panel"
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert @up_item.reload.syncing?
  end

  # The Accounts page's Sync button posts here too, without the panel's source.
  test "sync from the Accounts page goes back to it" do
    post sync_up_item_url(@up_item),
         headers: { "Accept" => "text/vnd.turbo-stream.html, text/html, application/xhtml+xml", "Referer" => accounts_url }

    assert_redirected_to accounts_url
  end

  # Redirecting back to Bank sync collapses the open connection row.
  test "update from the page re-renders the panel in place" do
    patch up_item_url(@up_item),
          params: { up_item: { name: "Renamed Up", access_token: "" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "up-providers-panel"
    assert_includes response.body, %(id="up-providers-panel")
    assert_equal "Renamed Up", @up_item.reload.name
    assert_equal "up-personal-token", @up_item.access_token
  end

  test "update with a new token clears requires_update and syncs" do
    @up_item.update!(status: :requires_update)
    UpItem.any_instance.stubs(:syncing?).returns(false)
    UpItem.any_instance.expects(:sync_later).once

    patch up_item_url(@up_item), params: { up_item: { access_token: "up-rotated-token" } }

    @up_item.reload
    assert_equal "up-rotated-token", @up_item.access_token
    assert @up_item.good?
  end

  test "an update without a new token leaves requires_update and starts no sync" do
    @up_item.update!(status: :requires_update)
    UpItem.any_instance.expects(:sync_later).never

    patch up_item_url(@up_item), params: { up_item: { name: "Renamed Up", access_token: "" } }

    assert @up_item.reload.requires_update?
    assert_equal "Renamed Up", @up_item.name
  end

  test "invalid create from the page shows the error in the panel" do
    post up_items_url,
         params: { up_item: { name: "Second Up", access_token: "" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "up-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("Access token can't be blank")
  end

  # The kit sends a new connection to the accounts page, where its first sync shows.
  test "create from the page goes to the accounts page and syncs the connection" do
    UpItem.any_instance.expects(:sync_later).once

    assert_difference "UpItem.count", 1 do
      post up_items_url,
           params: { up_item: { name: "", access_token: "another-token" } },
           as: :turbo_stream
    end

    assert_redirected_to accounts_path
    assert_equal I18n.t("up_items.default_connection_name"), UpItem.order(:created_at).last.name
  end

  test "linking without a usable connection asks for one to be set up" do
    @up_item.update_columns(access_token: "")

    get select_accounts_up_items_url, params: { up_item_id: @up_item.id }, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_includes response.body, I18n.t("up_items.setup_required.heading")
  end

  test "select accounts lists the connection's unlinked Up accounts with their type and currency" do
    Provider::Up.any_instance.stubs(:get_accounts).returns([
      up_payload("up_spend", "Spending", "TRANSACTIONAL"),
      up_payload("up_saver", "Rainy Day", "SAVER")
    ])

    get select_accounts_up_items_url, params: { up_item_id: @up_item.id, accountable_type: "Depository", return_to: "/accounts" }

    assert_response :success
    assert_select "input[type=checkbox][name='account_ids[]'][value=up_spend]"
    assert_select "input[type=checkbox][name='account_ids[]'][value=up_saver]"
    assert_select "input[type=hidden][name=accountable_type][value=Depository]"
    assert_select "input[type=hidden][name=return_to][value=?]", "/accounts"
    assert_select "input[type=hidden][name=up_item_id][value=?]", @up_item.id
    assert_includes response.body, "AUD · TRANSACTIONAL"
    assert_includes response.body, "Rainy Day"
  end

  # Up's account list carries balances and account names, so it is fetched each time, never cached.
  test "the select dialog keeps Up's account list out of the cache" do
    store = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(store)
    Provider::Up.any_instance.expects(:get_accounts).twice.returns([ up_payload("up_spend", "Spending", "TRANSACTIONAL") ])
    cache_key = UpItem::AccountFlow.cache_key(@up_item.family, @up_item)

    assert_nil store.read(cache_key)
    2.times do
      get select_accounts_up_items_url, params: { up_item_id: @up_item.id, accountable_type: "Depository" }
      assert_response :success
    end
    assert_nil store.read(cache_key)
  end

  test "linking selected Up accounts creates them as Up suggests" do
    UpItem.any_instance.stubs(:sync_later)
    Provider::Up.any_instance.stubs(:get_accounts).returns([ up_payload("up_saver", "Rainy Day", "SAVER", "250.00") ])

    assert_difference [ "Account.count", "AccountProvider.count" ], 1 do
      post link_accounts_up_items_url, params: { up_item_id: @up_item.id, accountable_type: "Depository", account_ids: [ "up_saver" ] }
    end

    account = @up_item.up_accounts.find_by!(account_id: "up_saver").account
    assert_equal [ "Rainy Day", 250, "AUD", "savings" ], [ account.name, account.balance, account.currency, account.accountable.subtype ]
    assert_redirected_to accounts_path
  end

  test "an existing account links to the Up account chosen by its Up id" do
    UpItem.any_instance.stubs(:sync_later)
    account = families(:dylan_family).accounts.create!(name: "Manual Spending", balance: 0, currency: "AUD", accountable: Depository.new)
    Provider::Up.any_instance.stubs(:get_accounts).returns([ up_payload("up_spend", "Spending", "TRANSACTIONAL") ])

    get select_existing_account_up_items_url, params: { up_item_id: @up_item.id, account_id: account.id }
    assert_select "input[type=radio][name=up_account_id][value=up_spend]"
    assert_select "input[type=hidden][name=up_item_id][value=?]", @up_item.id
    assert_select "input[type=hidden][name=return_to]" do |inputs|
      assert_predicate inputs.first["value"].to_s, :blank?
    end

    post link_existing_account_up_items_url, params: { up_item_id: @up_item.id, account_id: account.id, up_account_id: "up_spend" }

    assert_equal account, @up_item.up_accounts.find_by!(account_id: "up_spend").account
    assert_redirected_to accounts_path
  end

  test "setup preselects Up's suggested type and subtype, and leaves out a skipped account" do
    Provider::Up.any_instance.stubs(:get_accounts).returns([])
    saver = @up_item.up_accounts.create!(account_id: "up_saver", name: "Rainy Day", currency: "AUD", account_type: "SAVER")
    loan = @up_item.up_accounts.create!(account_id: "up_loan", name: "Home Loan", currency: "AUD", account_type: "HOME_LOAN")
    other = @up_item.up_accounts.create!(account_id: "up_other", name: "Joint", currency: "AUD", account_type: "SOMETHING_NEW")
    skipped = @up_item.up_accounts.create!(account_id: "up_skipped", name: "Old Saver", currency: "AUD", ignored: true)

    get setup_accounts_up_item_url(@up_item)

    assert_response :success
    assert_select "input[type=hidden][name='account_types[#{saver.id}]'][value=Depository]"
    assert_select "input[type=hidden][name='account_subtypes[#{saver.id}]'][value=savings]"
    assert_select "input[type=hidden][name='account_types[#{loan.id}]'][value=Loan]"
    assert_select "input[type=hidden][name='account_types[#{other.id}]'][value=skip]"
    assert_select "[role=option][data-value=Loan]"
    assert_select "li strong", text: I18n.t("up_items.setup_accounts.account_types.loan")
    assert_select "form[action=?]", complete_account_setup_up_item_path(@up_item)
    assert_not_includes response.body, skipped.name
  end

  test "setup shows a failed account fetch" do
    Provider::Up.any_instance.stubs(:get_accounts).raises(Provider::Up::UpError.new("Up is down", :server_error))

    get setup_accounts_up_item_url(@up_item)

    assert_response :success
    assert_includes response.body, I18n.t("up_items.setup_accounts.fetch_failed")
  end

  test "setup hides stored accounts after Up rejects the token until a refresh succeeds" do
    saver = @up_item.up_accounts.create!(account_id: "up_saver", name: "Rainy Day", currency: "AUD", account_type: "SAVER", current_balance: 250)
    error = Provider::Up::UpError.new("Invalid Up access token", :unauthorized)
    Provider::Up.any_instance.stubs(:get_accounts).raises(error).then.returns([ up_payload(saver.account_id, saver.name, "SAVER", "300.00") ])

    get setup_accounts_up_item_url(@up_item)

    assert_response :success
    assert_includes response.body, I18n.t("up_items.setup_accounts.fetch_failed")
    assert_select "input[name='account_types[#{saver.id}]']", count: 0
    assert_select "form[action=?] button[type=submit][disabled]", complete_account_setup_up_item_path(@up_item)

    get setup_accounts_up_item_url(@up_item)

    assert_response :success
    assert_select "input[name='account_types[#{saver.id}]'][value=Depository]"
    assert_select "form[action=?] button[type=submit]:not([disabled])", complete_account_setup_up_item_path(@up_item)
    assert_equal 300, saver.reload.current_balance
  end

  test "setup lists the accounts by name" do
    Provider::Up.any_instance.stubs(:get_accounts).returns([])
    @up_item.up_accounts.create!(account_id: "up_z", name: "Zebra Saver", currency: "AUD", account_type: "SAVER")
    @up_item.up_accounts.create!(account_id: "up_a", name: "Apple Spending", currency: "AUD", account_type: "TRANSACTIONAL")

    get setup_accounts_up_item_url(@up_item)

    assert_operator response.body.index("Apple Spending"), :<, response.body.index("Zebra Saver")
  end

  test "setup shows each account's currency and type under its name" do
    Provider::Up.any_instance.stubs(:get_accounts).returns([])
    @up_item.up_accounts.create!(account_id: "up_aud", name: "Holiday Saver", currency: "AUD", account_type: "SAVER")
    @up_item.up_accounts.create!(account_id: "up_usd", name: "Holiday Saver", currency: "USD", account_type: "SAVER")

    get setup_accounts_up_item_url(@up_item)

    assert_response :success
    assert_select "h3", text: "Holiday Saver", count: 2
    assert_select "h3 + p.text-xs.text-secondary", text: "AUD · SAVER", count: 1
    assert_select "h3 + p.text-xs.text-secondary", text: "USD · SAVER", count: 1
  end

  test "the accounts page shows the connection's card with its linked accounts" do
    up_account = @up_item.up_accounts.create!(account_id: "up_linked", name: "Spending", currency: "AUD")
    account = families(:dylan_family).accounts.create!(name: "Up Everyday Spending", balance: 0, currency: "AUD", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: up_account)

    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@up_item)}" do
      assert_select "a", text: /Up Everyday Spending/
    end
  end

  test "the card asks for a new token when Up rejected the old one" do
    @up_item.update!(status: :requires_update)

    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@up_item)}" do
      assert_select "a[href=?]", settings_providers_path, text: /#{I18n.t("up_items.up_item.update_credentials")}/
    end
    assert_includes response.body, I18n.t("up_items.up_item.requires_update")
  end

  test "the card shows no token prompt while Up accepts the token" do
    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@up_item)}" do
      assert_select "a", text: /#{I18n.t("up_items.up_item.update_credentials")}/, count: 0
    end
    assert_not_includes response.body, I18n.t("up_items.up_item.requires_update")
  end

  test "completing setup creates the chosen accounts and remembers a skip" do
    UpItem.any_instance.stubs(:sync_later)
    saver = @up_item.up_accounts.create!(account_id: "up_saver", name: "Rainy Day", currency: "AUD", account_type: "SAVER", current_balance: 10)
    skipped = @up_item.up_accounts.create!(account_id: "up_skip", name: "Old Saver", currency: "AUD", account_type: "SAVER")

    assert_difference "Account.count", 1 do
      post complete_account_setup_up_item_url(@up_item), params: {
        account_types: { saver.id => "Depository", skipped.id => "skip" },
        account_subtypes: { saver.id => "savings" }
      }
    end

    assert_redirected_to accounts_path
    assert_equal "savings", saver.reload.account.accountable.subtype
    assert skipped.reload.ignored?
  end

  test "an API failure while listing accounts shows the error dialog" do
    Provider::Up.any_instance.stubs(:get_accounts).raises(Provider::Up::UpError.new("Up is down", :server_error))

    get select_accounts_up_items_url, params: { up_item_id: @up_item.id }

    assert_response :success
    assert_not_includes response.body, "Up is down"
    assert_includes response.body, I18n.t("provider_items.provider_errors.unavailable")
    assert_includes response.body, I18n.t("up_items.api_error.heading")
  end

  test "the settings panel lists the connection with its forms" do
    get settings_providers_url(open: "up")

    assert_response :success
    assert_select "#up-providers-panel" do
      assert_select "a[href=?]", "https://api.up.com.au"
      [ "step_2", "step_3" ].each { |step| assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.providers.up_panel.#{step}")) }
      assert_select "form[action=?]", up_item_path(@up_item)
      assert_select "input[name='up_item[access_token]'][placeholder=?]", I18n.t("up_items.provider_panel.keep_access_token_placeholder")
      assert_select "form[action=?] input[name='up_item[access_token]'][placeholder=?]", up_items_path, I18n.t("up_items.provider_panel.access_token_placeholder")
      assert_select "form[action=?] input[name='up_item[name]'][value=?]", up_items_path, I18n.t("up_items.default_connection_name")
    end
  end

  private
    def up_payload(id, name, account_type, value = "0.00")
      { id: id, displayName: name, accountType: account_type, ownershipType: "INDIVIDUAL", balance: { currencyCode: "AUD", value: value } }
    end
end
