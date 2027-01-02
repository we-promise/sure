# frozen_string_literal: true

require "test_helper"

class RedbarkItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    SyncJob.stubs(:perform_later)

    @family = families(:dylan_family)
    @redbark_item = redbark_items(:one)
    @redbark_account = redbark_accounts(:savings_account)
  end

  test "create adds a new redbark connection" do
    family = users(:empty).family
    sign_in users(:empty)

    assert_difference "RedbarkItem.count", 1 do
      post redbark_items_url, params: {
        redbark_item: { api_key: "rbk_live_new_key" }
      }
    end

    item = family.redbark_items.order(:created_at).last
    assert_equal "rbk_live_new_key", item.api_key
  end

  test "create with blank api key is rejected" do
    assert_no_difference "RedbarkItem.count" do
      post redbark_items_url, params: {
        redbark_item: { api_key: "" }
      }
    end
  end

  test "invalid create from the page shows the error in the panel" do
    post redbark_items_url,
         params: { redbark_item: { api_key: "" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "redbark-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("Api key can't be blank")
  end

  # Redirecting back to Bank sync collapses the open connection row.
  test "update from the page re-renders the panel in place" do
    patch redbark_item_url(@redbark_item),
          params: { redbark_item: { name: "Renamed Redbark" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "redbark-providers-panel"
    assert_includes response.body, %(id="redbark-providers-panel")
    assert_equal "Renamed Redbark", @redbark_item.reload.name
  end

  test "update rotates the api key, clears requires_update and syncs" do
    @redbark_item.update!(status: :requires_update)
    RedbarkItem.any_instance.stubs(:syncing?).returns(false)
    RedbarkItem.any_instance.expects(:sync_later).once

    patch redbark_item_url(@redbark_item), params: {
      redbark_item: { api_key: "rbk_live_rotated" }
    }

    @redbark_item.reload
    assert_equal "rbk_live_rotated", @redbark_item.api_key
    assert @redbark_item.good?
  end

  test "an update without a new api key leaves requires_update and starts no sync" do
    @redbark_item.update!(status: :requires_update)
    RedbarkItem.any_instance.expects(:sync_later).never

    patch redbark_item_url(@redbark_item), params: {
      redbark_item: { name: "Renamed Redbark", api_key: "" }
    }

    assert @redbark_item.reload.requires_update?
    assert_equal "Renamed Redbark", @redbark_item.name
  end

  test "blank api key update preserves the stored key" do
    original_key = @redbark_item.api_key

    patch redbark_item_url(@redbark_item), params: {
      redbark_item: { api_key: "" }
    }

    assert_equal original_key, @redbark_item.reload.api_key
  end

  test "sync enqueues a sync" do
    RedbarkItem.any_instance.stubs(:syncing?).returns(false)
    RedbarkItem.any_instance.expects(:sync_later).once

    post sync_redbark_item_url(@redbark_item)
    assert_response :redirect
  end

  test "destroy schedules the connection for deletion" do
    delete redbark_item_url(@redbark_item)

    assert_redirected_to accounts_path
    assert @redbark_item.reload.scheduled_for_deletion?
  end

  test "select_accounts drops hostless and unroutable return paths" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ { id: "rb_new", name: "Everyday", currency: "AUD" } ])

    [ "///evil.example", "/%2fevil.example", "/\\evil.example", "/no-such-route-here" ].each do |return_to|
      get select_accounts_redbark_items_url, params: { return_to: return_to }

      assert_response :success
      assert_select "input[type=hidden][name=return_to]" do |inputs|
        assert_predicate inputs.first["value"].to_s, :blank?, "#{return_to} must not survive"
      end
    end
  end

  test "select_accounts keeps a routable same-site return path" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ { id: "rb_new", name: "Everyday", currency: "AUD" } ])

    get select_accounts_redbark_items_url, params: { return_to: "/accounts" }

    assert_select "input[type=hidden][name=return_to][value=?]", "/accounts"
  end

  test "complete_account_setup creates and links an account" do
    assert_difference "Account.count", 1 do
      post complete_account_setup_redbark_item_url(@redbark_item), params: {
        account_types: { @redbark_account.id => "Depository" }
      }
    end

    @redbark_account.reload
    assert @redbark_account.account_provider.present?
    assert_equal "Depository", @redbark_account.account.accountable_type
    assert_not @redbark_account.ignored?
  end

  test "complete_account_setup skip marks the account ignored" do
    assert_no_difference "Account.count" do
      post complete_account_setup_redbark_item_url(@redbark_item), params: {
        account_types: { @redbark_account.id => "skip" }
      }
    end

    assert @redbark_account.reload.ignored?
    assert_not RedbarkItem::AccountFlow.new(family: @family, item: @redbark_item.reload).unlinked_provider_accounts.exists?(id: @redbark_account.id)
  end

  include ProviderLinkAuthorizationTests
  provider_link_authorization_tests(
    select_url: :select_existing_account_redbark_items_url,
    link_url: :link_existing_account_redbark_items_url,
    target: ->(owner) {
      @family.accounts.create!(owner: owner, name: "Manual Savings", balance: 0, currency: "AUD",
                               accountable: Depository.create!(subtype: "savings"))
    },
    provider_account: -> {
      id = SecureRandom.uuid
      @redbark_item.redbark_accounts.create!(id: id, redbark_account_id: id, name: "Redbark Saver",
                                             currency: "AUD", current_balance: 100)
    },
    provider_param: :redbark_account_id,
    prepare: -> {
      accounts = @redbark_item.redbark_accounts.reload.map do |redbark_account|
        { id: redbark_account.redbark_account_id, name: redbark_account.name, institutionName: "Bank",
          currency: "AUD", type: "transaction" }
      end
      RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns(accounts)
    },
    refused_as_missing: "redbark_items"
  )

  test "complete_account_setup persists the chosen sync_start_date on the account" do
    start_date = 6.months.ago.to_date

    assert_difference "Account.count", 1 do
      post complete_account_setup_redbark_item_url(@redbark_item), params: {
        account_types: { @redbark_account.id => "Depository" },
        account_extras: { @redbark_account.id => { sync_start_date: start_date.to_s } }
      }
    end

    assert_equal start_date, @redbark_account.reload.sync_start_date
  end

  test "complete_account_setup without a sync_start_date leaves it blank" do
    post complete_account_setup_redbark_item_url(@redbark_item), params: {
      account_types: { @redbark_account.id => "Depository" }
    }

    assert_nil @redbark_account.reload.sync_start_date
  end

  test "complete_account_setup rejects an out-of-range sync_start_date" do
    out_of_range_date = 8.years.ago.to_date

    assert_no_difference "Account.count" do
      post complete_account_setup_redbark_item_url(@redbark_item), params: {
        account_types: { @redbark_account.id => "Depository" },
        account_extras: { @redbark_account.id => { sync_start_date: out_of_range_date.to_s } }
      }
    end

    assert_not @redbark_account.reload.account_provider.present?
    assert_nil @redbark_account.sync_start_date
  end

  test "setup still offers the stored accounts when the refresh fails" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).raises(Provider::Redbark::Error.new("Redbark is down", :server_error))

    get setup_accounts_redbark_item_url(@redbark_item)

    assert_response :success
    assert_includes response.body, I18n.t("redbark_items.setup_accounts.fetch_failed")
    assert_not_includes response.body, "Redbark is down"
    message = I18n.t("provider_items.provider_errors.unavailable")
    assert_includes response.body, I18n.t("redbark_items.setup_accounts.api_error", message: message)
    assert_select "input[type=hidden][name='account_types[#{@redbark_account.id}]'][value=Depository]"
    assert_select "form[action=?] button[type=submit][disabled]", complete_account_setup_redbark_item_path(@redbark_item), count: 0
  end

  test "setup_accounts pre-fills the stored sync_start_date instead of resetting it" do
    stored_date = 6.months.ago.to_date
    @redbark_account.update!(sync_start_date: stored_date)

    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([])

    get setup_accounts_redbark_item_url(@redbark_item)

    assert_select "input#sync_start_date_#{@redbark_account.id}[name='account_extras[#{@redbark_account.id}][sync_start_date]'][value='#{stored_date}']"
  end

  test "setup_accounts pre-fills the default history window when no date is stored" do
    assert_nil @redbark_account.sync_start_date, "precondition: the account has no stored sync_start_date"
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([])

    get setup_accounts_redbark_item_url(@redbark_item)

    default_date = RedbarkAccount::DEFAULT_INITIAL_HISTORY_DAYS.days.ago.to_date
    assert_select "input#sync_start_date_#{@redbark_account.id}[value='#{default_date}']"
  end

  test "setup offers Depository first for each account, and leaves out a skipped one" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([])
    skipped = @redbark_item.redbark_accounts.create!(redbark_account_id: "rb_skipped", name: "Skipped Saver", currency: "AUD", ignored: true)

    get setup_accounts_redbark_item_url(@redbark_item)

    assert_select "input[type=hidden][name='account_types[#{@redbark_account.id}]'][value=Depository]"
    assert_not_includes response.body, skipped.name
  end

  test "select_existing_account offers the connection's unlinked accounts for an existing account" do
    account = @family.accounts.create!(name: "Manual Saver", balance: 0, currency: "AUD", accountable: Depository.new)
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ { id: "rb_new", name: "Everyday", institutionName: "Bank", currency: "AUD", type: "transaction" } ])

    get select_existing_account_redbark_items_url, params: { account_id: account.id }

    assert_response :success
    assert_select "input[type=radio][name=redbark_account_id][value=rb_new]"
    assert_includes response.body, "Bank - Everyday"
    assert_includes response.body, I18n.t("redbark_items.select_existing_account.title", account_name: "Manual Saver")
  end

  test "an API failure while listing accounts shows the error dialog" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).raises(Provider::Redbark::Error.new("Redbark is down", :server_error))

    get select_accounts_redbark_items_url

    assert_response :success
    assert_not_includes response.body, "Redbark is down"
    assert_includes response.body, I18n.t("provider_items.provider_errors.unavailable")
    assert_includes response.body, I18n.t("redbark_items.api_error.heading")
  end

  test "linking without a connection asks for one to be set up" do
    @redbark_item.destroy!

    get select_accounts_redbark_items_url, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_includes response.body, ERB::Util.html_escape(I18n.t("redbark_items.setup_required.not_configured_title"))
    assert_includes response.body, "Return here to link your accounts"
    assert_not_includes response.body, "Enter your API key below", "the modal has no API key field"
  end

  test "the card asks for new credentials when the connection needs them" do
    @redbark_item.update!(status: :requires_update)
    sign_in users(:family_admin)

    get accounts_path

    assert_select "##{ActionView::RecordIdentifier.dom_id(@redbark_item)}" do
      assert_select "a[href=?]", settings_providers_path, text: /#{I18n.t("redbark_items.redbark_item.update_credentials")}/
    end
    assert_includes response.body, I18n.t("redbark_items.redbark_item.requires_update")
  end

  test "Add Account offers a history start date for each new account" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ { id: "rb_new", name: "Everyday", currency: "AUD" } ])

    get select_accounts_redbark_items_url, params: { accountable_type: "Depository" }

    default_date = RedbarkAccount::DEFAULT_INITIAL_HISTORY_DAYS.days.ago.to_date
    assert_select "input[type=date][name='account_extras[rb_new][sync_start_date]'][value='#{default_date}']"
  end

  test "linking from Add Account saves the chosen history start date before the first sync" do
    start_date = 4.years.ago.to_date
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([
      { id: "rb_new", name: "Everyday", currency: "AUD" },
      { id: "rb_other", name: "Saver", currency: "AUD" }
    ])

    assert_difference "Account.count", 1 do
      post link_accounts_redbark_items_url, params: {
        account_ids: [ "rb_new" ],
        accountable_type: "Depository",
        account_extras: {
          "rb_new" => { sync_start_date: start_date.to_s },
          "rb_other" => { sync_start_date: start_date.to_s }
        }
      }
    end

    linked = @redbark_item.redbark_accounts.find_by!(redbark_account_id: "rb_new")
    assert linked.account_provider.present?
    assert_equal start_date, linked.sync_start_date
    assert_nil @redbark_item.redbark_accounts.find_by(redbark_account_id: "rb_other")&.sync_start_date, "an account that was not selected keeps no date"
  end

  test "linking from Add Account without a history date leaves it blank" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ { id: "rb_new", name: "Everyday", currency: "AUD" } ])

    post link_accounts_redbark_items_url, params: { account_ids: [ "rb_new" ], accountable_type: "Depository", account_extras: { "rb_new" => { sync_start_date: "" } } }

    linked = @redbark_item.redbark_accounts.find_by!(redbark_account_id: "rb_new")
    assert linked.account_provider.present?
    assert_nil linked.sync_start_date
  end

  test "linking from Add Account with an out-of-range history date links nothing" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ { id: "rb_new", name: "Everyday", currency: "AUD" } ])

    assert_no_difference [ "Account.count", "AccountProvider.count" ] do
      post link_accounts_redbark_items_url, params: { account_ids: [ "rb_new" ], accountable_type: "Depository", account_extras: { "rb_new" => { sync_start_date: 8.years.ago.to_date.to_s } } }
    end

    assert_redirected_to new_account_path
    assert_match(/sync start date/i, flash[:alert])
    assert_no_match(/#{Regexp.escape(I18n.t("redbark_items.errors.unexpected_error"))}/, flash[:alert])
  end

  test "Add Account prefills the history start date an account already has" do
    stored_date = 3.years.ago.to_date
    @redbark_item.redbark_accounts.create!(redbark_account_id: "rb_new", name: "Everyday", currency: "AUD", sync_start_date: stored_date)
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([
      { id: "rb_new", name: "Everyday", currency: "AUD" },
      { id: "rb_fresh", name: "Saver", currency: "AUD" }
    ])

    get select_accounts_redbark_items_url, params: { accountable_type: "Depository" }

    assert_select "input[type=date][name='account_extras[rb_new][sync_start_date]'][value='#{stored_date}']"
    assert_select "input[type=date][name='account_extras[rb_fresh][sync_start_date]'][value='#{RedbarkAccount::DEFAULT_INITIAL_HISTORY_DAYS.days.ago.to_date}']"
  end

  test "Add Account lets an account keep a stored history date older than the lookback limit" do
    stored_date = (RedbarkAccount::MAX_SYNC_START_DATE_LOOKBACK_DAYS + 10).days.ago.to_date
    row = @redbark_item.redbark_accounts.create!(redbark_account_id: "rb_new", name: "Everyday", currency: "AUD")
    row.update_column(:sync_start_date, stored_date)
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([
      { id: "rb_new", name: "Everyday", currency: "AUD" },
      { id: "rb_fresh", name: "Saver", currency: "AUD" }
    ])

    get select_accounts_redbark_items_url, params: { accountable_type: "Depository" }

    assert_select "input[name='account_extras[rb_new][sync_start_date]'][value='#{stored_date}'][min='#{stored_date}']"
    assert_select "input[name='account_extras[rb_fresh][sync_start_date]'][min='#{RedbarkAccount::MAX_SYNC_START_DATE_LOOKBACK_DAYS.days.ago.to_date}']"

    assert_difference "Account.count", 1 do
      post link_accounts_redbark_items_url, params: { account_ids: [ "rb_new" ], accountable_type: "Depository", account_extras: { "rb_new" => { sync_start_date: stored_date.iso8601 } } }
    end
    assert_equal stored_date, row.reload.sync_start_date
  end

  test "an account set up from the card gets no opening balance from the cached balance" do
    row = new_unlinked_row(current_balance: 100)

    post complete_account_setup_redbark_item_url(@redbark_item), params: { account_types: { row.id => "Depository" } }

    account = row.reload.current_account
    assert_equal 100, account.balance
    assert_not account.has_opening_anchor?
  end

  test "an account linked from Add Account gets no opening balance" do
    RedbarkItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ { id: "rb_new", name: "Everyday", currency: "AUD" } ])

    post link_accounts_redbark_items_url, params: { account_ids: [ "rb_new" ], accountable_type: "Depository" }

    account = @redbark_item.redbark_accounts.find_by!(redbark_account_id: "rb_new").current_account
    assert_not account.has_opening_anchor?
  end

  test "an account set up from a row with a cached balance keeps its older balances" do
    row = new_unlinked_row(current_balance: 100)
    start_date = 4.years.ago.to_date

    post complete_account_setup_redbark_item_url(@redbark_item), params: {
      account_types: { row.id => "Depository" },
      account_extras: { row.id => { sync_start_date: start_date.iso8601 } }
    }
    row.update!(raw_transactions_payload: [ 3, 1 ].map do |years|
      { id: "deposit_#{years}", date: years.years.ago.to_date.iso8601, amount: "50.00", description: "Deposit", status: "posted" }
    end)
    RedbarkAccount::Processor.new(row.reload).process
    account = row.current_account.reload
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    assert_equal 100, account.balances.find_by!(date: Date.current, currency: "AUD").balance
    assert_equal 50, account.balances.find_by!(date: 30.months.ago.to_date, currency: "AUD").balance
  end

  test "an account set up before its first balance keeps a deposit older than two years" do
    row = new_unlinked_row(current_balance: nil)

    post complete_account_setup_redbark_item_url(@redbark_item), params: {
      account_types: { row.id => "Depository" },
      account_extras: { row.id => { sync_start_date: 4.years.ago.to_date.iso8601 } }
    }
    row.update!(current_balance: 100, raw_transactions_payload: [ { id: "deposit_1", date: 3.years.ago.to_date.iso8601, amount: "100.00", description: "Deposit", status: "posted" } ])
    RedbarkAccount::Processor.new(row.reload).process
    account = row.current_account.reload
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    assert_equal 100, account.balances.find_by!(date: 30.months.ago.to_date, currency: "AUD").balance
    assert_equal 100, account.balances.find_by!(date: Date.current, currency: "AUD").balance
  end

  private

    def new_unlinked_row(current_balance:)
      @redbark_item.redbark_accounts.create!(
        redbark_account_id: "rb_saver_#{SecureRandom.hex(3)}", connection_id: "conn_test", name: "Test Saver",
        currency: "AUD", provider: "fiskil", account_type: "depository", current_balance: current_balance
      )
    end
end
