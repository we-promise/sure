require "test_helper"

class IbkrItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @ibkr_item = ibkr_items(:configured_item)
  end

  # Redirecting back to Bank sync would collapse the open connection row.
  test "sync from the panel re-renders the panel in place" do
    post sync_ibkr_item_url(@ibkr_item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: "ibkr-providers-panel"
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert @ibkr_item.reload.syncing?
  end

  # The Accounts page's Sync button posts here too, without the panel's source.
  test "sync from the Accounts page goes back to it" do
    post sync_ibkr_item_url(@ibkr_item),
         headers: { "Accept" => "text/vnd.turbo-stream.html, text/html, application/xhtml+xml", "Referer" => accounts_url }

    assert_redirected_to accounts_url
  end

  test "select_existing_account renders available ibkr accounts" do
    get select_existing_account_ibkr_items_url, params: { account_id: accounts(:investment).id }

    assert_response :success
    assert_includes response.body, ibkr_accounts(:main_account).name
  end

  test "create redirects to accounts on success" do
    assert_difference "IbkrItem.count", 1 do
      post ibkr_items_url, params: {
        ibkr_item: {
          query_id: "QUERYNEW",
          token: "TOKENNEW"
        }
      }
    end

    assert_redirected_to accounts_path
  end

  test "update redirects to accounts on success" do
    patch ibkr_item_url(@ibkr_item), params: {
      ibkr_item: {
        query_id: "",
        token: ""
      }
    }

    assert_redirected_to accounts_path
  end

  test "invalid create from the page shows the error in the panel" do
    post ibkr_items_url,
         params: { ibkr_item: { query_id: "", token: "" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "ibkr-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("can't be blank")
  end

  test "update from the page re-renders the panel in place instead of leaving for accounts" do
    patch ibkr_item_url(@ibkr_item),
          params: { ibkr_item: { query_id: "", token: "" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "ibkr-providers-panel"
    assert_includes response.body, %(id="ibkr-providers-panel")
  end

  test "complete_account_setup creates investment account and provider link" do
    assert_difference "Account.count", 1 do
      assert_difference "AccountProvider.count", 1 do
        post complete_account_setup_ibkr_item_url(@ibkr_item), params: {
          account_ids: [ ibkr_accounts(:main_account).id ]
        }
      end
    end

    created_account = Account.order(created_at: :desc).first
    assert_equal "Investment", created_account.accountable_type
    assert_equal "brokerage", created_account.accountable.subtype
    assert_redirected_to accounts_path

    ibkr_accounts(:main_account).reload
    assert_equal created_account, ibkr_accounts(:main_account).current_account
  end

  test "link_existing_account links manual investment account" do
    account = accounts(:investment)

    assert_difference "AccountProvider.count", 1 do
      post link_existing_account_ibkr_items_url, params: {
        account_id: account.id,
        ibkr_account_id: ibkr_accounts(:main_account).id
      }
    end

    assert_redirected_to account_path(account)
    ibkr_accounts(:main_account).reload
    assert_equal account, ibkr_accounts(:main_account).current_account
  end

  test "link_existing_account rejects already linked ibkr account" do
    original_account = accounts(:investment)
    ibkr_account = ibkr_accounts(:main_account)
    AccountProvider.create!(account: original_account, provider: ibkr_account)

    replacement_account = Account.create!(
      family: @ibkr_item.family,
      owner: @user,
      name: "Replacement Brokerage Account",
      balance: 2500,
      cash_balance: 2500,
      currency: "USD",
      accountable: Investment.create!(subtype: "brokerage")
    )

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_ibkr_items_url, params: {
        account_id: replacement_account.id,
        ibkr_account_id: ibkr_account.id
      }
    end

    assert_redirected_to account_path(replacement_account)
    assert_equal "This Interactive Brokers account is already linked.", flash[:alert]
    ibkr_account.reload
    assert_equal original_account, ibkr_account.current_account
  end

  include ProviderLinkAuthorizationTests
  provider_link_authorization_tests(
    select_url: :select_existing_account_ibkr_items_url,
    link_url: :link_existing_account_ibkr_items_url,
    target: ->(owner) {
      @user.family.accounts.create!(owner: owner, name: "Manual Brokerage", balance: 0, currency: "USD",
                                    accountable: Investment.create!(subtype: "brokerage"))
    },
    provider_account: -> {
      @ibkr_item.ibkr_accounts.create!(name: "IBKR", ibkr_account_id: "U#{SecureRandom.hex(4)}",
                                       currency: "USD", current_balance: 1000)
    },
    provider_param: :ibkr_account_id,
    setup_url: ->(record) { setup_accounts_ibkr_item_url(record.ibkr_item) },
    unshared_as_missing: true
  )

  test "select accounts leaves the Add Account modal for Settings at the top level" do
    families(:dylan_family).ibkr_items.update_all(scheduled_for_deletion: true)

    get select_accounts_ibkr_items_url, headers: { "Turbo-Frame" => "modal" }

    # A redirect would be followed inside the frame and the flash lost.
    assert_response :success
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", settings_providers_path
    assert_equal I18n.t("ibkr_items.select_accounts.not_configured"), flash[:alert]
  end

  test "create adds a second connection with a unique default name" do
    assert_difference "@user.family.ibkr_items.count", 1 do
      post ibkr_items_url, params: { ibkr_item: { query_id: "QUERY2", token: "TOKEN2" } }
    end

    assert_redirected_to accounts_path
    assert_equal "Interactive Brokers 2", @user.family.ibkr_items.order(:created_at).last.name
  end

  test "create keeps the connection name the user typed" do
    post ibkr_items_url, params: { ibkr_item: { name: "IBKR Ireland", query_id: "QUERY2", token: "TOKEN2" } }

    assert @user.family.ibkr_items.exists?(name: "IBKR Ireland")
  end

  test "update renames a connection and keeps credentials when left blank" do
    patch ibkr_item_url(@ibkr_item), params: { ibkr_item: { name: "IBKR US", query_id: "", token: "" } }

    @ibkr_item.reload
    assert_equal "IBKR US", @ibkr_item.name
    assert_equal "QUERY123", @ibkr_item.query_id
    assert_equal "TOKEN123", @ibkr_item.token
  end

  test "update with a blank name keeps the current name" do
    patch ibkr_item_url(@ibkr_item), params: { ibkr_item: { name: "", query_id: "", token: "" } }

    assert_equal "Interactive Brokers", @ibkr_item.reload.name
  end

  test "select_accounts opens the connection given by ibkr_item_id" do
    second = @user.family.ibkr_items.create!(name: "IBKR Ireland", query_id: "Q2", token: "T2")

    get select_accounts_ibkr_items_url(ibkr_item_id: second.id)

    assert_redirected_to setup_accounts_ibkr_item_path(second)
  end

  test "select_existing_account only lists accounts from the chosen connection" do
    second = @user.family.ibkr_items.create!(name: "IBKR US", query_id: "Q2", token: "T2")
    other = second.ibkr_accounts.create!(name: "US IBKR", ibkr_account_id: "U7654321", currency: "USD")

    get select_existing_account_ibkr_items_url, params: { account_id: accounts(:investment).id, ibkr_item_id: second.id }

    assert_response :success
    assert_includes response.body, other.name
    assert_not_includes response.body, ibkr_accounts(:main_account).name
  end

  test "invalid create keeps the typed connection name but never the credentials" do
    post ibkr_items_url,
         params: { ibkr_item: { name: "IBKR Ireland", query_id: "", token: "SECRET-TOKEN" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "ibkr-providers-panel"
    assert_includes response.body, 'value="IBKR Ireland"'
    assert_not_includes response.body, "SECRET-TOKEN"
  end

  test "select_existing_account skips connections scheduled for deletion" do
    @ibkr_item.update!(scheduled_for_deletion: true)

    get select_existing_account_ibkr_items_url, params: { account_id: accounts(:investment).id }

    assert_response :success
    assert_not_includes response.body, ibkr_accounts(:main_account).name
  end
end
