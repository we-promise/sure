require "test_helper"

class AccountsControllerTest < ActionDispatch::IntegrationTest
  include ActionView::RecordIdentifier
  include OnchainTestHelper
  include EntriesTestHelper
  include TradeRepublicSessionTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:depository)
  end

  test "the account type list names bank accounts and says what they cover" do
    get new_account_url

    assert_select "dialog a[href^='#{new_depository_path}']", text: /\ABank account\s+Checking, savings or cash\z/
    assert_select "dialog a[href^='#{new_investment_path}']", text: /\AInvestment\z/
    assert_select "dialog a", text: /\ACash\z/, count: 0

    get new_account_url(classification: "liability")
    assert_select "dialog a[href^='#{new_depository_path}']", count: 0
    assert_select "dialog a[href^='#{new_credit_card_path}']"
  end

  test "bank accounts are still grouped under Cash" do
    get accounts_url

    assert_select "p", text: "Cash"
  end

  test "should get index" do
    get accounts_url
    assert_response :success
    assert_select "p.ml-auto.privacy-sensitive"
  end

  test "index rejects JSON requests as not acceptable" do
    get accounts_url, headers: { "Accept" => "application/json" }
    assert_response :not_acceptable
  end

  # Every provider but FinanceKit, which lists its accounts on its own, shows its
  # connections here through the query its adapter declares.
  test "index loads each provider's connections with its declared query" do
    listed = Provider::Factory.connection_declarations.select { |declaration| declaration[:lists][:accounts_index] }
    assert_equal Provider::Factory.connection_declarations.map { |declaration| declaration[:key] } - %w[financekit],
                 listed.map { |declaration| declaration[:key] }

    get accounts_url
    assert_response :success

    listed.each do |declaration|
      expected = declaration[:lists][:accounts_index].call(@user.family.public_send(declaration[:association])).to_a
      assert_equal expected.map(&:id), @controller.view_assigns["#{declaration[:key]}_items"].map(&:id), declaration[:key]
    end
  end

  # `ordered` lists the newest connection first; /accounts shows Trading 212 and
  # Sharesight connections oldest first.
  test "index lists Trading 212 connections oldest first" do
    family = @user.family
    family.trading212_items.destroy_all
    older = family.trading212_items.create!(name: "Older", api_key: "k1", api_secret: "s1", created_at: 2.days.ago)
    newer = family.trading212_items.create!(name: "Newer", api_key: "k2", api_secret: "s2", created_at: 1.day.ago)
    assert_equal [ newer.id, older.id ], family.trading212_items.ordered.ids

    get accounts_url

    assert_equal [ older.id, newer.id ], @controller.view_assigns["trading212_items"].map(&:id)
  end

  # The empty state shows only while there is nothing to list: no manual or Apple
  # Wallet accounts and no provider connections the viewer may see. These are the
  # lists the page has always checked.
  test "the index is empty only when no account or connection is listed" do
    controller = AccountsController.new
    lists = %i[@manual_accounts @financekit_accounts @plaid_items @simplefin_items @lunchflow_items
               @truelayer_items @redbark_items @akahu_items @up_items @monobank_items @fio_items
               @enable_banking_items @coinstats_items @coinbase_items @mercury_items @brex_items
               @ibkr_items @snaptrade_items @indexa_capital_items @sophtron_items @binance_items
               @kraken_items @coinspot_items @questrade_items @wise_items @onchain_wallet_items
               @trade_republic_items @trading212_items @sharesight_items]
    assert_equal Provider::Factory.connection_declarations.size + 1, lists.size

    lists.each { |list| controller.instance_variable_set(list, []) }
    assert controller.send(:accounts_index_empty?)

    lists.each do |list|
      controller.instance_variable_set(list, [ :listed ])
      assert_not controller.send(:accounts_index_empty?), "#{list} is not counted"
      controller.instance_variable_set(list, [])
    end
  end

  test "index shows the empty state for a family with nothing to list, and not once it has a connection" do
    sign_in user = users(:empty)
    AccountsController::INDEX_CONNECTIONS.each { |connection| user.family.public_send(connection[:association]).destroy_all }
    assert_empty user.family.accounts

    get accounts_url
    assert_response :success
    assert_includes response.body, I18n.t("accounts.empty.no_accounts")

    user.family.brex_items.create!(name: "Brex", token: "token")
    get accounts_url
    assert_response :success
    assert_not_includes response.body, I18n.t("accounts.empty.no_accounts")
  end

  test "the index sync preload covers every provider's connections" do
    keys = Provider::Factory.connection_declarations.filter_map { |declaration| declaration[:key] if declaration[:lists][:accounts_index] }
    assert_equal Provider::Factory.connection_declarations.map { |declaration| declaration[:key] } - %w[financekit], keys

    controller = AccountsController.new
    controller.instance_variable_set(:@manual_accounts, [])
    controller.instance_variable_set(:@financekit_accounts, [])
    keys.each { |key| controller.instance_variable_set(:"@#{key}_items", [ key ]) }
    controller.instance_variable_set(:@financekit_items, [ "financekit" ])

    Sync.expects(:latest_by_syncable).with { |syncables| syncables.sort == keys.sort }.returns({})
    Sync.stubs(:latest_completed_by_syncable).returns({})
    Sync.stubs(:syncing_by_syncable).returns({})

    controller.send(:preload_latest_sync_metadata_for_index!)
  end

  test "account reconciliation indicator renders only on the account page" do
    create_transaction(account: @account, name: "Unreconciled", amount: 10)

    get account_url(@account)

    assert_response :success
    assert_not_includes response.body, I18n.t("accounts.reconciliation_indicator.needs_attention")

    @user.family.update!(manual_reconciliation: true)

    get account_url(@account)

    assert_response :success
    assert_equal 1, response.body.scan(I18n.t("accounts.reconciliation_indicator.needs_attention")).size

    get accounts_url

    assert_response :success
    assert_not_includes response.body, I18n.t("accounts.reconciliation_indicator.needs_attention")

    get root_url

    assert_response :success
    assert_not_includes response.body, I18n.t("accounts.reconciliation_indicator.needs_attention")
  end

  # Opening the account groups makes the list scroll; reserving the scrollbar's
  # space keeps the sidebar from shifting sideways when it appears.
  test "the sidebar keeps room for its scrollbar" do
    get root_url

    assert_select "#sidebar-scroll[class*='[scrollbar-gutter:stable]']"
  end

  test "show points an unmatched transaction with a counterpart to the transfer matcher" do
    outflow = create_transaction(account: @account, name: "Hint outflow", amount: 500, date: Date.current)
    create_transaction(account: accounts(:credit_card), name: "Hint inflow", amount: -500, date: Date.current)

    get account_url(@account)

    assert_response :success
    assert_select "a[href='#{new_transaction_transfer_match_path(outflow)}']", text: I18n.t("transactions.transaction.transfer_hint")
  end

  test "show filters account activity to uncategorized transactions" do
    uncategorized = create_transaction(account: @account, name: "Uncategorized Filter Target", category: nil)
    categorized = create_transaction(account: @account, name: "Categorized Filter Decoy", category: categories(:food_and_drink))

    get account_url(@account, q: { categories: [ Category::UNCATEGORIZED_FILTER_VALUE ] })

    assert_response :success
    assert_match uncategorized.name, response.body
    assert_no_match categorized.name, response.body
  end

  test "index delegates whole-row account clicks to the account link" do
    get accounts_url

    assert_response :success
    doc = Nokogiri::HTML::Document.parse(response.body)
    row = doc.at_css("turbo-frame##{dom_id(@account)} [data-controller='clickable-row']")
    account_link = row.at_css("a[data-clickable-row-target='link']")

    assert_equal "click->clickable-row#open", row["data-action"]
    assert_equal account_path(@account), account_link["href"]
  end

  test "index shows the excluded-from-reports indicator with its explanation" do
    @account.update!(exclude_from_reports: true)

    get accounts_url

    assert_response :success
    doc = Nokogiri::HTML::Document.parse(response.body)
    frame = doc.at_css("turbo-frame##{dom_id(@account)}")
    text = I18n.t("accounts.account.excluded_from_reports_indicator")
    panel = frame.css("[role='tooltip']").find { |node| node.text.strip == text }
    assert panel, "expected a tooltip panel with the indicator text"
    assert_nil panel.at_css("svg"), "the tooltip panel should show text, not the icon"

    trigger = frame.at_css("[aria-describedby='#{panel["id"]}']")
    assert_equal "button", trigger.name
    assert_equal eye_off_icon_paths, trigger.css("svg path").map { |path| path["d"] }, "the trigger should be the eye-off icon"
  end

  test "index omits the excluded-from-reports indicator for included accounts" do
    @account.update!(exclude_from_reports: false)

    get accounts_url

    assert_response :success
    frame = Nokogiri::HTML::Document.parse(response.body).at_css("turbo-frame##{dom_id(@account)}")
    text = I18n.t("accounts.account.excluded_from_reports_indicator")
    assert_empty frame.css("[role='tooltip']").select { |node| node.text.strip == text }
    assert_not_includes frame.text, text
  end

  test "index localizes the Plaid add accounts action" do
    ensure_tailwind_build
    @user.update!(locale: "de")

    get accounts_url

    assert_response :success
    assert_select "a[href=?]",
                  edit_plaid_item_path(plaid_items(:one), add_accounts: true),
                  text: "Konten hinzufügen",
                  count: 1
  end

  test "index renders kraken items" do
    kraken_item = kraken_items(:one)
    get accounts_url
    assert_response :success
    assert_select "##{dom_id(kraken_item)}"
  end

  test "index titles each ibkr connection with its own name" do
    first = ibkr_items(:configured_item)
    first.update!(name: "IBKR Ireland")
    second = @user.family.ibkr_items.create!(name: "IBKR US", query_id: "Q2", token: "T2")

    get accounts_url

    assert_response :success
    assert_select "##{dom_id(first)}", text: /IBKR Ireland/
    assert_select "##{dom_id(second)}", text: /IBKR US/
  end

  test "index renders on-chain wallet items" do
    register_fake_chain!
    item = create_onchain_wallet_item(family: @user.family)
    onchain_account = create_onchain_wallet_account(item: item)
    onchain_account.ensure_account_provider!(accounts(:investment))

    get accounts_url

    assert_response :success
    # Without this the wallet is invisible here: its accounts carry a provider
    # link, so Account.manual excludes them, and no provider section claimed them.
    assert_select "##{dom_id(item, :accounts_index)}"
    # The card carries the same actions menu every other provider card does.
    assert_select "form[action=?]", sync_onchain_wallet_item_path(item)
    assert_select "form[action=?]", onchain_wallet_item_path(item)
  ensure
    unregister_fake_chain!
  end

  test "index does not leak wallet accounts a member was never given" do
    register_fake_chain!
    admin = users(:family_admin)
    member = users(:family_member)
    item = create_onchain_wallet_item(family: admin.family)

    shared = accounts(:investment)
    unshared = accounts(:credit_card)
    [ shared, unshared ].each_with_index do |account, index|
      account.update!(owner: admin)
      account.account_shares.destroy_all
      row = create_onchain_wallet_account(
        item: item,
        address: "#{OnchainTestHelper::FAKE_ADDRESS}#{index}"
      )
      row.ensure_account_provider!(account)
    end
    shared.account_shares.create!(user: member, permission: "read_only")

    sign_in member
    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item, :accounts_index)}"
    # The item is surfaced as soon as ONE of its accounts is accessible, so
    # rendering them all would hand a partially-authorised member the names and
    # balances of accounts nobody shared with them.
    assert_includes response.body, shared.name
    assert_not_includes response.body, unshared.name
  ensure
    unregister_fake_chain!
  end

  # #3630. A provider card is admitted for a member as soon as ONE of its
  # accounts is shared with them, so the card must list only the accounts this
  # viewer may see. The unshared account is renamed to something no other part
  # of the page can print, so its absence proves the card filtered it.
  test "a partially shared member sees only their account on a Plaid card" do
    shared, unshared = link_two_accounts_to(plaid_items(:one)) do |item, index|
      item.plaid_accounts.create!(
        name: "Second Plaid Account", plaid_id: "acc_235_#{index}", plaid_type: "investment",
        currency: "USD", current_balance: 10
      )
    end

    sign_in users(:family_member)
    get accounts_url

    assert_response :success
    assert_select "##{dom_id(plaid_items(:one))}"
    assert_select "turbo-frame##{dom_id(shared)}", count: 1
    assert_select "turbo-frame##{dom_id(unshared)}", count: 0
    assert_not_includes response.body, unshared.name
  end

  test "an admin still sees every account on a Plaid card" do
    shared, unshared = link_two_accounts_to(plaid_items(:one)) do |item, index|
      item.plaid_accounts.create!(
        name: "Second Plaid Account", plaid_id: "acc_235_#{index}", plaid_type: "investment",
        currency: "USD", current_balance: 10
      )
    end

    get accounts_url

    assert_response :success
    assert_select "turbo-frame##{dom_id(shared)}", count: 1
    assert_select "turbo-frame##{dom_id(unshared)}", count: 1
  end

  test "a partially shared member sees only their account on a SimpleFIN card" do
    item = SimplefinItem.create!(family: families(:dylan_family), name: "Conn 235", access_url: "https://example.com/access")
    shared, unshared = link_two_accounts_to(item) do |sf_item, index|
      sf_item.simplefin_accounts.create!(
        name: "SF #{index}", account_id: "sf_235_#{index}", currency: "USD",
        current_balance: 1, account_type: "depository"
      )
    end

    sign_in users(:family_member)
    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item)}"
    assert_select "turbo-frame##{dom_id(shared)}", count: 1
    assert_select "turbo-frame##{dom_id(unshared)}", count: 0
    assert_not_includes response.body, unshared.name
  end

  # The card's other name-bearing lists. The sync summary's detail rows come
  # from the connection's last sync and name the accounts and transactions
  # involved, so they follow the same rule as the account list: shown only to
  # a viewer who can see every account on the connection. Counts stay.
  test "a partially shared member does not see account names in a card's sync summary" do
    item = plaid_items(:one)
    _shared, unshared = link_two_accounts_to(item) do |p_item, index|
      p_item.plaid_accounts.create!(
        name: "Second Plaid Account", plaid_id: "acc_235_#{index}", plaid_type: "investment",
        currency: "USD", current_balance: 10
      )
    end
    item.syncs.create!(status: "completed", sync_stats: {
      "tx_seen" => 1, "tx_skipped" => 1,
      "skip_details" => [ { "name" => "Secret Txn 235", "reason" => "excluded", "account_name" => unshared.name } ],
      "total_errors" => 1,
      "errors" => [ { "name" => unshared.name, "message" => "Import failed 235" } ]
    })

    sign_in users(:family_member)
    get accounts_url

    assert_response :success
    assert_not_includes response.body, unshared.name
    assert_not_includes response.body, "Secret Txn 235"
  end

  test "a CoinStats card warns when its last sync left balances or positions unrefreshed" do
    item = CoinstatsItem.create!(family: families(:dylan_family), name: "CoinStats", api_key: "key")
    item.syncs.create!(status: "completed", sync_stats: { "total_errors" => 1 })

    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item)}", text: /#{Regexp.escape(I18n.t("coinstats_items.coinstats_item.partial_sync_warning"))}/
  end

  test "a CoinStats card shows no warning after a sync without errors" do
    item = CoinstatsItem.create!(family: families(:dylan_family), name: "CoinStats", api_key: "key")
    item.syncs.create!(status: "completed", sync_stats: { "total_errors" => 1 }, created_at: 2.hours.ago)
    item.syncs.create!(status: "completed", sync_stats: { "total_errors" => 0 })

    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item)}"
    assert_not_includes response.body, I18n.t("coinstats_items.coinstats_item.partial_sync_warning")
  end

  test "an admin still sees the account names in a card's sync summary" do
    item = plaid_items(:one)
    link_two_accounts_to(item) do |p_item, index|
      p_item.plaid_accounts.create!(
        name: "Second Plaid Account", plaid_id: "acc_235_#{index}", plaid_type: "investment",
        currency: "USD", current_balance: 10
      )
    end
    item.syncs.create!(status: "completed", sync_stats: {
      "tx_seen" => 1, "tx_skipped" => 1,
      "skip_details" => [ { "name" => "Secret Txn 235", "reason" => "excluded", "account_name" => "x" } ]
    })

    get accounts_url

    assert_response :success
    assert_includes response.body, "Secret Txn 235"
  end

  test "a partially shared member does not see unshared names in SimpleFIN's stale-pending and replacement banners" do
    item = SimplefinItem.create!(family: families(:dylan_family), name: "Conn 235", access_url: "https://example.com/access")
    _shared, unshared = link_two_accounts_to(item) do |sf_item, index|
      sf_item.simplefin_accounts.create!(
        name: "SF #{index}", account_id: "sf_235_#{index}", currency: "USD",
        current_balance: 1, account_type: "depository"
      )
    end
    SimplefinItem.any_instance.stubs(:stale_pending_status)
                 .returns({ count: 2, message: "2 pending", accounts: [ unshared.name ] })
    item.syncs.create!(status: "completed", sync_stats: {
      "replacement_suggestions" => [ {
        "dormant_sfa_id" => item.simplefin_accounts.find_by!(account_id: "sf_235_1").id,
        "active_sfa_id" => item.simplefin_accounts.find_by!(account_id: "sf_235_0").id,
        "sure_account_id" => unshared.id
      } ]
    })

    sign_in users(:family_member)
    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item)}"
    assert_not_includes response.body, unshared.name
  end

  # The card header names the connected institution when there is only one.
  # That institution is the unshared account's as much as the shared one's,
  # so it follows the same rule as the other names on the card.
  test "a partially shared member does not see the connection's institution name" do
    item = SimplefinItem.create!(family: families(:dylan_family), name: "Conn 235", access_url: "https://example.com/access")
    link_two_accounts_to(item) do |sf_item, index|
      sf_item.simplefin_accounts.create!(
        name: "SF #{index}", account_id: "sf_235_#{index}", currency: "USD",
        current_balance: 1, account_type: "depository"
      )
    end
    SimplefinItem.any_instance.stubs(:connected_institutions).returns([ { "name" => "Hidden Bank 235" } ])

    sign_in users(:family_member)
    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item)}"
    assert_not_includes response.body, "Hidden Bank 235"
  end

  test "an admin still sees the connection's institution name" do
    item = SimplefinItem.create!(family: families(:dylan_family), name: "Conn 235", access_url: "https://example.com/access")
    link_two_accounts_to(item) do |sf_item, index|
      sf_item.simplefin_accounts.create!(
        name: "SF #{index}", account_id: "sf_235_#{index}", currency: "USD",
        current_balance: 1, account_type: "depository"
      )
    end
    SimplefinItem.any_instance.stubs(:connected_institutions).returns([ { "name" => "Hidden Bank 235" } ])

    get accounts_url

    assert_response :success
    assert_includes response.body, "Hidden Bank 235"
  end

  # The SnapTrade card's brokerage line is built from every
  # account on the connection. With one brokerage it prints that brokerage's
  # name, so a member shared only the nameless account would read the other's.
  test "a partially shared member does not see a SnapTrade connection's brokerage" do
    item = snaptrade_items(:configured_item)
    # The fixture accounts name two brokerages, which makes the line a count.
    # Cleared so the only brokerage left is the unshared account's.
    item.snaptrade_accounts.update_all(brokerage_name: nil)
    link_two_accounts_to(item) do |st_item, index|
      st_item.snaptrade_accounts.create!(
        name: "ST #{index}", snaptrade_account_id: "st_235_#{index}", currency: "USD",
        current_balance: 1, brokerage_name: (index.zero? ? nil : "Hidden Broker 235")
      )
    end

    sign_in users(:family_member)
    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item)}"
    assert_not_includes response.body, "Hidden Broker 235"
  end

  test "an admin still sees a SnapTrade connection's brokerage" do
    item = snaptrade_items(:configured_item)
    # The fixture accounts name two brokerages, which makes the line a count.
    # Cleared so the only brokerage left is the unshared account's.
    item.snaptrade_accounts.update_all(brokerage_name: nil)
    link_two_accounts_to(item) do |st_item, index|
      st_item.snaptrade_accounts.create!(
        name: "ST #{index}", snaptrade_account_id: "st_235_#{index}", currency: "USD",
        current_balance: 1, brokerage_name: (index.zero? ? nil : "Hidden Broker 235")
      )
    end

    get accounts_url

    assert_response :success
    assert_includes response.body, "Hidden Broker 235"
  end

  test "a partially shared member sees only their account on a Kraken card" do
    item = kraken_items(:one)
    shared, unshared = link_two_accounts_to(item) do |k_item, index|
      k_item.kraken_accounts.create!(
        name: "Kraken #{index}", account_id: "kraken_235_#{index}", account_type: "combined",
        currency: "USD", current_balance: 1, extra: {}
      )
    end

    sign_in users(:family_member)
    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item)}"
    assert_select "turbo-frame##{dom_id(shared)}", count: 1
    assert_select "turbo-frame##{dom_id(unshared)}", count: 0
  end

  test "a partially shared member does not see stale-rate warnings for an unshared Kraken account" do
    item = kraken_items(:one)
    shared, unshared = link_two_accounts_to(item) do |k_item, index|
      k_item.kraken_accounts.create!(
        name: "Kraken #{index}", account_id: "kraken_stale_#{index}", account_type: "combined",
        currency: "USD", current_balance: 1,
        extra: index.zero? ? {} : { "kraken" => { "stale_rate" => "true", "rate_target_date" => "2001-02-03" } }
      )
    end

    sign_in users(:family_member)
    get accounts_url
    assert_response :success
    assert_select "##{dom_id(item)}"
    assert_not_includes response.body, "2001-02-03"

    sign_in users(:family_admin)
    get accounts_url
    assert_includes response.body, "2001-02-03"
  end

  test "a partially shared member does not see a Trade Republic connection's data-quality totals" do
    item = trade_republic_items(:configured_item)
    # The fixture item already has one portfolio and one cash account, and
    # the database allows one of each kind per connection.
    link_two_accounts_to(item) do |_item, index|
      trade_republic_accounts(index.zero? ? :main_account : :cash_account)
    end
    title = I18n.t("trade_republic_items.trade_republic_item.data_quality.title")

    sign_in users(:family_member)
    get accounts_url
    assert_response :success
    assert_select "##{dom_id(item)}"
    assert_not_includes response.body, title

    sign_in users(:family_admin)
    get accounts_url
    assert_includes response.body, title
  end

  # The default trail ends on "Accounts", which is never a link, so an account's
  # page had no way back to the accounts list.
  test "show links the Accounts crumb back to the accounts list" do
    get account_url(@account)

    assert_response :success
    assert_select "[data-breadcrumbs] a[href=?]", accounts_path, text: I18n.t("breadcrumbs.accounts")
    assert_select "[data-breadcrumbs] > span:last-child", text: @account.name
  end

  test "the accounts list itself stays the unlinked current crumb" do
    get accounts_url

    assert_response :success
    assert_select "[data-breadcrumbs] a[href=?]", accounts_path, count: 0
    assert_select "[data-breadcrumbs] > span:last-child", text: I18n.t("breadcrumbs.accounts")
  end

  test "index offers a QR login on a Trade Republic connection that needs one" do
    item = trade_republic_items(:configured_item)
    item.update!(session_blob: trade_republic_session_blob(expires_at: 1.minute.ago))

    get accounts_url

    assert_response :success
    assert_select "##{dom_id(item)} [data-trade-republic-qr-initiate-url-value='#{initiate_qr_login_trade_republic_item_path(item)}']"
    assert_select "##{dom_id(item)} [data-trade-republic-qr-return-url-value='#{accounts_path}']"
    # Until then a sync can only fail.
    assert_select "##{dom_id(item)} form[action='#{sync_trade_republic_item_path(item)}'] button[disabled]"
  end

  test "index shows when a Trade Republic login expires" do
    item = trade_republic_items(:configured_item)
    item.update!(session_blob: trade_republic_session_blob(expires_at: 5.hours.from_now))

    get accounts_url

    assert_response :success
    assert_includes response.body, I18n.t("trade_republic_items.trade_republic_item.session_expires_in",
                                          time: "about 5 hours", at: I18n.l(item.reload.session_expires_at, format: :short))
    assert_select "##{dom_id(item)} [data-controller='trade-republic-qr']", count: 0
  end

  test "index renders trading212 items" do
    trading212_item = trading212_items(:configured_item)
    get accounts_url
    assert_response :success
    assert_select "##{dom_id(trading212_item)}"
  end

  test "index renders only accessible accounts for a visible trading212 item" do
    accessible_account = accounts(:depository)
    inaccessible_account = accounts(:investment)
    trading212_item = trading212_items(:configured_item)
    trading212_accounts(:main_account).ensure_account_provider!(accessible_account)
    trading212_item.trading212_accounts.create!(
      name: "Private Trading 212 Account",
      trading212_account_id: "t212_private_123",
      currency: "USD",
      current_balance: 1000,
      cash_balance: 100,
      raw_positions_payload: [],
      raw_orders_payload: [],
      raw_dividends_payload: [],
      raw_transactions_payload: []
    ).ensure_account_provider!(inaccessible_account)
    sign_in users(:family_member)

    get accounts_url

    assert_response :success
    assert_select "##{dom_id(trading212_item)}"
    assert_select "turbo-frame##{dom_id(accessible_account)}", count: 1
    assert_select "turbo-frame##{dom_id(inaccessible_account)}", count: 0
  end

  test "index renders only trading212 items with accessible accounts for members" do
    shared_account = accounts(:credit_card)
    trading212_accounts(:main_account).ensure_account_provider!(shared_account)
    sign_in users(:family_member)

    get accounts_url

    assert_response :success
    assert_select "##{dom_id(trading212_items(:configured_item))}"
    assert_select "##{dom_id(trading212_items(:pending_setup_item))}", count: 0
  end

  test "should get show" do
    get account_url(@account)
    assert_response :success
  end

  test "show lists positions that went below zero in the account status" do
    account = accounts(:investment)
    # An import that records a sale without its purchase, as a provider or CSV can.
    account.entries.create!(
      name: "Sell 3 shares of MSFT", date: 3.days.ago.to_date, amount: -1200, currency: "USD",
      entryable: Trade.new(security: securities(:msft), qty: -3, price: 400, currency: "USD", investment_activity_label: "Sell")
    )
    Holding::Materializer.new(account, strategy: :forward).materialize_holdings

    get account_url(account)

    assert_response :success
    assert_select "[data-testid='account-health-status']", text: /Microsoft \(MSFT\): below zero from/
  end

  test "show has no account status for a healthy account" do
    get account_url(@account)

    assert_response :success
    assert_select "[data-testid='account-health-status']", count: 0
  end

  test "a member who cannot open the account does not see its status" do
    account = accounts(:investment)
    account.syncs.create!(status: :failed, failed_at: 1.hour.ago)
    sign_in users(:family_member)

    get account_url(account)

    assert_response :not_found
    assert_not_includes response.body, I18n.t("accounts.health_status.sync_failed.message")
  end

  test "a member sees the status of an account shared with them" do
    @account.syncs.create!(status: :failed, failed_at: 1.hour.ago)
    sign_in users(:family_member)

    get account_url(@account)

    assert_response :success
    assert_select "[data-testid='account-health-status']", text: /#{I18n.t("accounts.health_status.sync_failed.message")}/
  end

  test "show renders the scheduled balance tooltip when a scheduled transaction exists" do
    create_transaction(account: @account, amount: 200, date: 3.days.from_now.to_date)

    get account_url(@account)

    assert_response :success
    assert_select "[data-controller='DS--tooltip']"
  end

  test "show adds the scheduled projection to the investment value tooltip" do
    investment_account = accounts(:investment)
    create_transaction(account: investment_account, amount: 200, date: 3.days.from_now.to_date)

    get account_url(investment_account)

    assert_response :success
    assert_select "[role='tooltip']", text: /#{I18n.t("investments.value_tooltip.projected")}/
  end

  test "show omits the scheduled projection from the investment value tooltip without scheduled entries" do
    get account_url(accounts(:investment))

    assert_response :success
    assert_select "[role='tooltip']", text: /#{I18n.t("investments.value_tooltip.projected")}/, count: 0
  end

  test "show renders the balance chart as drag-selectable for a custom date range" do
    get account_url(@account)

    assert_response :success
    assert_select "#lineChart[data-time-series-chart-selectable-value='true']"
  end

  test "show honors a custom start_date/end_date range" do
    start_date = 15.days.ago.to_date
    end_date = Date.current

    get account_url(@account), params: { start_date: start_date.to_s, end_date: end_date.to_s }

    assert_response :success
    # If the params were ignored, the user's default preset would render as the
    # checked option instead of the custom row.
    assert_select "a[role='menuitemradio'][aria-checked='true'][href*='period=']", count: 0
    assert_select "a[role='menuitemradio'][aria-checked='true'][href*='start_date=']", count: 1
  end

  test "the activity filter menu offers the same filters as transactions except the account tab" do
    get activity_filters_account_url(@account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }

    assert_response :success
    assert_select "turbo-frame#account-activity-filter-menu"
    # The account search applies no attachment filter, so the menu leaves it out.
    assert_select "#transaction-filters-menu button[data-id=?]", "attachment_filter", count: 0
    assert_select "#transaction-filters-menu button[data-id=?]", "account_filter", count: 0
    assert_select "#transaction-filters-menu button[data-id=?]", "category_filter", count: 1
    assert_select "#transaction-filters-menu button[data-id=?]", "tag_filter", count: 1
    assert_select "#transaction-filters-menu button[data-id=?]", "merchant_filter", count: 1
    assert_select "#transaction-filters-menu button[data-id=?]", "type_filter", count: 1
  end

  test "show filters activity by category and excludes non-Transaction entries" do
    categorized = create_transaction(name: "Categorized", amount: 50, account: @account, category: categories(:food_and_drink))
    uncategorized = create_transaction(name: "Uncategorized", amount: 60, account: @account)
    valuation = @account.entries.create!(
      name: "Balance update", date: 1.day.ago.to_date, amount: 1000, currency: "USD", entryable: Valuation.new
    )

    get account_url(@account), params: { q: { categories: [ "Food & Drink" ] } }

    assert_response :success
    assert_select "##{dom_id(categorized)}"
    assert_select "##{dom_id(uncategorized)}", count: 0
    assert_select "##{dom_id(valuation)}", count: 0
  end

  test "activity filter menu carries no account_ids or active_accounts_only field, which the account page does not accept" do
    params = { q: { account_ids: [ accounts(:credit_card).id ], active_accounts_only: "false" } }

    get account_url(@account), params: params
    assert_response :success
    assert_select "input[name='q[account_ids][]']", count: 0
    assert_select "input[name='q[active_accounts_only]']", count: 0

    get activity_filters_account_url(@account), params: params, headers: { "Turbo-Frame" => "account-activity-filter-menu" }
    assert_response :success
    assert_select "#transaction-filters-menu"
    assert_select "input[name='q[account_ids][]']", count: 0
    assert_select "input[name='q[active_accounts_only]']", count: 0
  end

  test "show filters activity by reconciliation status on a manual account" do
    @user.family.update!(manual_reconciliation: true)
    cleared = create_transaction(name: "Cleared", amount: 50, account: @account)
    cleared.update!(reconciled_status: "cleared")
    unreconciled = create_transaction(name: "Unreconciled", amount: 60, account: @account)

    get account_url(@account), params: { q: { reconcile_status: [ "cleared" ] } }

    assert_response :success
    assert_select "##{dom_id(cleared)}"
    assert_select "##{dom_id(unreconciled)}", count: 0

    get activity_filters_account_url(@account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }
    assert_select "#transaction-filters-menu button[data-id=?]", "reconcile_status_filter"
  end

  test "show hides the reconciliation filter on a synced account and drops the param" do
    @user.family.update!(manual_reconciliation: true)
    synced_account = accounts(:connected)
    entry = create_transaction(name: "Synced entry", amount: 50, account: synced_account)

    get account_url(synced_account), params: { q: { reconcile_status: [ "unreconciled" ] } }

    assert_response :success
    assert_select "##{dom_id(entry)}"

    get activity_filters_account_url(synced_account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }, params: { q: { reconcile_status: [ "unreconciled" ] } }
    assert_select "#transaction-filters-menu button[data-id=?]", "reconcile_status_filter", count: 0
    assert_select "#transaction-filters-menu button[data-id=?]", "category_filter", count: 1
  end

  test "reconcile_all marks every transaction on a manual account and keeps statement data" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    first = create_transaction(account: account, name: "First", amount: 10)
    second = create_transaction(account: account, name: "Second", amount: 20)
    valuation = create_valuation(account: account, date: 2.days.ago.to_date)
    other_account_entry = create_transaction(account: accounts(:credit_card), name: "Other account")
    reconciled_at = 2.days.ago.change(usec: 0)
    first.update_columns(reconciled_at: reconciled_at)

    patch reconcile_all_account_url(account), params: { reconciled_status: "reconciled" }

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.reconcile_all.success", count: 2, status: I18n.t("transactions.reconcile.statuses.reconciled")), flash[:notice]
    assert_equal %w[reconciled reconciled], [ first, second ].map { |entry| entry.reload.reconciled_status }
    assert_equal reconciled_at, first.reload.reconciled_at
    assert_equal "unreconciled", valuation.reload.reconciled_status
    assert_equal "unreconciled", other_account_entry.reload.reconciled_status
  end

  test "reconcile_all rejects a synced account" do
    @user.family.update!(manual_reconciliation: true)
    account = accounts(:connected)
    entry = create_transaction(account: account, name: "Synced")

    patch reconcile_all_account_url(account), params: { reconciled_status: "reconciled" }

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.reconcile_all.not_manual_account"), flash[:alert]
    assert_equal "unreconciled", entry.reload.reconciled_status
  end

  test "reconcile_all rejects an unknown status" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    entry = create_transaction(account: account, name: "Untouched")

    patch reconcile_all_account_url(account), params: { reconciled_status: "bogus" }

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.reconcile_all.invalid_status"), flash[:alert]
    assert_equal "unreconciled", entry.reload.reconciled_status
  end

  test "reconcile_all returns not found when manual reconciliation is disabled" do
    account = create_manual_account
    entry = create_transaction(account: account, name: "Untouched")

    patch reconcile_all_account_url(account), params: { reconciled_status: "reconciled" }

    assert_response :not_found
    assert_equal "unreconciled", entry.reload.reconciled_status
  end

  test "reconcile_all requires write permission" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    entry = create_transaction(account: account, name: "Untouched")
    member = users(:family_member)
    account.account_shares.create!(user: member, permission: "read_only")

    sign_in member
    patch reconcile_all_account_url(account), params: { reconciled_status: "reconciled" }

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert_equal "unreconciled", entry.reload.reconciled_status
  end

  test "show offers bulk reconciliation only on an eligible manual account" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    create_transaction(account: account, name: "Transaction")

    get account_url(account)

    assert_response :success
    assert_select "[data-testid='account-menu']" do
      assert_select "button", text: /#{I18n.t("accounts.show.menu.reconcile_all.unreconciled")}/
      assert_select "button", text: /#{I18n.t("accounts.show.menu.reconcile_all.cleared")}/
      assert_select "button", text: /#{I18n.t("accounts.show.menu.reconcile_all.reconciled")}/
    end
    assert_select "form[action=?]", reconcile_all_account_path(account, reconciled_status: "reconciled")
  end

  test "show hides bulk reconciliation without the family setting" do
    account = create_manual_account
    create_transaction(account: account, name: "Transaction")

    get account_url(account)

    assert_response :success
    assert_select "form[action=?]", reconcile_all_account_path(account, reconciled_status: "reconciled"), count: 0
  end

  test "show hides bulk reconciliation on a synced account" do
    @user.family.update!(manual_reconciliation: true)
    account = accounts(:connected)
    create_transaction(account: account, name: "Synced")

    get account_url(account)

    assert_response :success
    assert_select "form[action=?]", reconcile_all_account_path(account, reconciled_status: "reconciled"), count: 0
  end

  test "show hides bulk reconciliation on an account without transactions" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account

    get account_url(account)

    assert_response :success
    assert_select "form[action=?]", reconcile_all_account_path(account, reconciled_status: "reconciled"), count: 0
  end

  test "show hides bulk reconciliation from a read-only share" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    create_transaction(account: account, name: "Transaction")
    member = users(:family_member)
    account.account_shares.create!(user: member, permission: "read_only")

    sign_in member
    get account_url(account)

    assert_response :success
    assert_select "form[action=?]", reconcile_all_account_path(account, reconciled_status: "reconciled"), count: 0
  end

  test "reconcile_all allows a member with full_control" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    entry = create_transaction(account: account, name: "Shared")
    member = users(:family_member)
    account.account_shares.create!(user: member, permission: "full_control")

    sign_in member
    patch reconcile_all_account_url(account), params: { reconciled_status: "cleared" }

    assert_redirected_to account_url(account)
    assert_equal "cleared", entry.reload.reconciled_status
  end

  test "reconcile_all treats a missing status as invalid" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    entry = create_transaction(account: account, name: "Untouched")

    patch reconcile_all_account_url(account)

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.reconcile_all.invalid_status"), flash[:alert]
    assert_equal "unreconciled", entry.reload.reconciled_status
  end

  test "reconcile_all reports zero updates for an account without transactions" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account

    patch reconcile_all_account_url(account), params: { reconciled_status: "cleared" }

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.reconcile_all.success", count: 0, status: I18n.t("transactions.reconcile.statuses.cleared")), flash[:notice]
  end

  test "reconcile_all does not reach an account in another family" do
    @user.family.update!(manual_reconciliation: true)
    other_account = Account.create!(
      family: families(:inactive_trial),
      name: "Someone else's account",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )

    patch reconcile_all_account_url(other_account), params: { reconciled_status: "reconciled" }

    assert_response :not_found
  end

  test "show hides bulk reconciliation on an account with only valuations" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    create_valuation(account: account, date: 2.days.ago.to_date)

    get account_url(account)

    assert_response :success
    assert_select "form[action=?]", reconcile_all_account_path(account, reconciled_status: "reconciled"), count: 0
  end

  test "the bulk reconciliation items carry a confirmation" do
    @user.family.update!(manual_reconciliation: true)
    account = create_manual_account
    create_transaction(account: account, name: "Transaction")

    get account_url(account)

    assert_response :success
    Entry.reconciled_statuses.each_key do |status|
      assert_select "form[action=?] button[data-turbo-confirm]",
                    reconcile_all_account_path(account, reconciled_status: status)
    end
  end

  test "show hides balance updates on a linked account by default" do
    account = accounts(:connected)
    transaction = create_transaction(account: account, name: "Linked Transaction")
    balance_update = create_valuation(account: account, date: 2.days.ago.to_date)

    get account_url(account)

    assert_response :success
    assert_select "##{dom_id(transaction)}"
    assert_select "##{dom_id(balance_update)}", count: 0

    get activity_filters_account_url(account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }
    assert_select "#transaction-filters-menu button[data-id=?]", "balance_updates_filter", count: 1
    assert_select "input[type=checkbox][name=?]:not([checked])", "q[balance_updates]"
  end

  test "show lists balance updates on a linked account when the preference is on" do
    account = accounts(:connected)
    balance_update = create_valuation(account: account, date: 2.days.ago.to_date, name: "Manual balance update")
    @user.update_show_balance_updates(true)

    get account_url(account)

    assert_response :success
    assert_select "##{dom_id(balance_update)}", text: /Synced balance/
    assert_select "#account-activity-filters li", count: 0

    # Nothing left to switch in the filter: it shows as on, and points to Preferences.
    get activity_filters_account_url(account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }
    assert_select "input[type=checkbox][name=?][checked][disabled]", "q[balance_updates]"
  end

  test "the activity filter shows balance updates for one view without saving the preference" do
    account = accounts(:connected)
    balance_update = create_valuation(account: account, date: 2.days.ago.to_date)

    get account_url(account), params: { q: { balance_updates: "show", search: "Valuation" } }

    assert_response :success
    assert_select "##{dom_id(balance_update)}"
    assert_select "#account-activity-filters li", count: 2
    assert_select "#account-activity-filters li", text: /Synced balances/
    assert_not @user.reload.show_balance_updates?
  end

  test "clearing the balance updates badge hides them again and keeps the other filters" do
    account = accounts(:connected)

    delete clear_filter_account_url(account), params: {
      q: { balance_updates: "show", search: "Valuation" },
      param_key: "balance_updates",
      param_value: "show"
    }

    assert_redirected_to account_url(account, q: { search: "Valuation" }, tab: "activity", page: nil, per_page: nil)
  end

  test "show lists balance updates on a manual account without offering the filter" do
    balance_update = create_valuation(account: @account, date: 2.days.ago.to_date)

    get account_url(@account)

    assert_response :success
    assert_select "##{dom_id(balance_update)}"

    get activity_filters_account_url(@account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }
    assert_select "#transaction-filters-menu", count: 1
    assert_select "#transaction-filters-menu button[data-id=?]", "balance_updates_filter", count: 0
  end

  test "show omits the balance updates filter on a linked account without any" do
    account = accounts(:connected)
    account.entries.balance_updates.destroy_all

    get activity_filters_account_url(account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }

    assert_response :success
    assert_select "#transaction-filters-menu", count: 1
    assert_select "#transaction-filters-menu button[data-id=?]", "balance_updates_filter", count: 0
  end

  # The menu loads when its popover opens. Until then the active filters ride
  # along as hidden inputs, so a search typed first keeps them.
  test "show defers the activity filter menu and keeps the active filters in the search form" do
    get account_url(@account), params: { q: { categories: [ "Food & Drink" ], amount: "12", amount_operator: "less", search: "grocery" } }

    assert_response :success
    assert_select "#transaction-filters-menu", count: 0
    assert_select "form#entries-search turbo-frame#account-activity-filter-menu[loading=lazy]" do |frame|
      src = frame.first["src"]
      assert_includes src, activity_filters_account_path(@account)
      assert_includes CGI.unescape(src), "q[categories][]=Food & Drink"
    end
    assert_select "form#entries-search turbo-frame#account-activity-filter-menu input[type=hidden][name=?][value=?]", "q[categories][]", "Food & Drink"
    assert_select "form#entries-search turbo-frame#account-activity-filter-menu input[type=hidden][name=?][value=?]", "q[amount]", "12"
    assert_select "form#entries-search turbo-frame#account-activity-filter-menu input[type=hidden][name=?][value=?]", "q[amount_operator]", "less"
    assert_select "form#entries-search turbo-frame#account-activity-filter-menu input[name=?]", "q[search]", count: 0
  end

  test "the activity filter menu checks the active filters" do
    get activity_filters_account_url(@account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }, params: { q: { categories: [ "Food & Drink" ] } }

    assert_response :success
    assert_select "input[type=checkbox][name=?][value=?][checked]", "q[categories][]", "Food & Drink"
    assert_select "#transaction-filters-menu a[href=?]", account_path(@account, tab: "activity")
  end

  test "the activity filter menu ignores blank filters when showing the clear link" do
    get activity_filters_account_url(@account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }, params: { q: { categories: [ "" ], amount_operator: "equal" } }

    assert_response :success
    assert_select "#transaction-filters-menu a[href=?]", account_path(@account, tab: "activity"), count: 0
  end

  test "the activity filter menu does not reach an account in another family" do
    other_account = Account.create!(
      family: families(:inactive_trial),
      name: "Someone else's account",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )

    get activity_filters_account_url(other_account), headers: { "Turbo-Frame" => "account-activity-filter-menu" }

    assert_response :not_found
  end

  test "show renders a badge for each active filter" do
    get account_url(@account), params: { q: { categories: [ "Food & Drink" ], search: "grocery" } }

    assert_response :success
    assert_select "#account-activity-filters li", count: 2
  end

  test "show renders badge delete links that preserve the other active filters" do
    get account_url(@account), params: { q: { categories: [ "Food & Drink" ], search: "grocery" } }

    assert_response :success
    doc = Nokogiri::HTML::Document.parse(response.body)
    badge = doc.css("#account-activity-filters li").find { |li| li.text.include?("Food & Drink") }
    form = badge&.at_css("form")

    assert_not_nil form, "expected the category badge to render a delete form"
    action_uri = URI.parse(form["action"])
    action_params = Rack::Utils.parse_nested_query(action_uri.query)

    # Regression: the badge's delete link must carry the *other* active
    # filters along (like clear_filter_transactions_path does via
    # request.query_parameters), or clearing one filter wipes them all.
    assert_equal "grocery", action_params.dig("q", "search"),
      "clearing the category badge must not drop the search filter from the delete link"
  end

  test "clear_filter removes only the targeted filter value and preserves the rest" do
    delete clear_filter_account_url(@account), params: {
      q: { categories: [ "Food & Drink" ], search: "grocery" },
      param_key: "categories",
      param_value: "Food & Drink"
    }

    assert_redirected_to account_url(@account, q: { search: "grocery" }, tab: "activity", page: nil, per_page: nil)
  end

  test "clear_filter keeps the chart's range and view" do
    delete clear_filter_account_url(@account), params: {
      q: { start_date: "2026-01-05", end_date: "2026-02-10" },
      start_date: "2026-01-05", end_date: "2026-02-10", chart_view: "balance",
      param_key: "start_date",
      param_value: "2026-01-05"
    }

    assert_redirected_to account_url(@account, q: { end_date: "2026-02-10" }, tab: "activity",
                                               start_date: "2026-01-05", end_date: "2026-02-10", chart_view: "balance")
  end

  test "show's period links keep the activity filters but not the dates of the range they replace" do
    get account_url(@account), params: {
      start_date: "2026-01-05", end_date: "2026-02-10",
      q: { start_date: "2026-01-05", end_date: "2026-02-10", search: "grocery" }
    }

    assert_response :success
    preset = css_select("a[role='menuitemradio']").find { |link| link["href"].include?("period=last_90_days") }
    query = Rack::Utils.parse_nested_query(URI.parse(preset["href"]).query)
    assert_equal({ "search" => "grocery" }, query["q"])
  end

  test "show's chart-view select keeps a dragged range and the activity filters" do
    get account_url(accounts(:investment)), params: {
      start_date: "2026-01-05", end_date: "2026-02-10",
      q: { start_date: "2026-01-05", end_date: "2026-02-10", search: "grocery" }
    }

    assert_response :success
    form = css_select("form").find { |f| f.at_css("select[name='chart_view']") }
    hidden = form.css("input[type='hidden']").to_h { |input| [ input["name"], input["value"] ] }
    assert_equal "2026-01-05", hidden["start_date"]
    assert_equal "2026-02-10", hidden["end_date"]
    assert_equal "2026-01-05", hidden["q[start_date]"]
    assert_equal "2026-02-10", hidden["q[end_date]"]
    assert_equal "grocery", hidden["q[search]"]
  end

  test "show's chart-view select carries no range for a preset period" do
    get account_url(accounts(:investment)), params: { period: "last_90_days" }

    assert_response :success
    form = css_select("form").find { |f| f.at_css("select[name='chart_view']") }
    names = form.css("input[type='hidden']").map { |input| input["name"] }
    assert_not_includes names, "start_date"
    assert_not_includes names, "end_date"
  end

  test "show's activity search keeps the chart's range and view for its badges' clear links" do
    get account_url(accounts(:investment)), params: {
      start_date: "2026-01-05", end_date: "2026-02-10", chart_view: "holdings_balance", tab: "activity"
    }

    assert_response :success
    form = css_select("form").find { |f| f.at_css("input[name='q[search]']") }
    hidden = form.css("input[type='hidden']").to_h { |input| [ input["name"], input["value"] ] }
    assert_equal "2026-01-05", hidden["start_date"]
    assert_equal "2026-02-10", hidden["end_date"]
    assert_equal "holdings_balance", hidden["chart_view"]
  end

  test "clear_filter drops the amount_operator once amount is cleared" do
    delete clear_filter_account_url(@account), params: {
      q: { amount: "50", amount_operator: "equal" },
      param_key: "amount",
      param_value: "50"
    }

    assert_redirected_to account_url(@account, q: nil, tab: "activity", page: nil, per_page: nil)
  end

  test "show renders without missing translations" do
    get account_url(@account)

    assert_response :success
    assert_empty response.body.scan(/translation missing: [\w.]+/).uniq
  end

  test "sync all requests fresh Plaid transactions before syncing the family" do
    sequence = sequence("manual sync all")
    Family.any_instance
      .expects(:request_plaid_transactions_refreshes_later)
      .with(source: "AccountsController#sync_all")
      .in_sequence(sequence)
    Family.any_instance.expects(:sync_later).once.in_sequence(sequence)

    post sync_all_accounts_url

    assert_redirected_to accounts_url
  end

  test "sync all continues when Plaid refresh orchestration cannot be enqueued" do
    PlaidTransactionsRefreshAllJob.stubs(:perform_later).raises(RedisClient::Error, "Redis unavailable")
    Family.any_instance.expects(:sync_later).once

    post sync_all_accounts_url

    assert_redirected_to accounts_url
  end

  test "show avoids N+1 transfer queries across paginated entries" do
    queries = capture_sql_queries { get account_url(@account) }
    assert_response :success

    # Per-row transfer lookups (N+1 pattern) hit transfers with a single id
    # Preloading batches them into IN(...) — assert no single-id lookups remain
    per_row_transfer = queries.count { |q|
      q.match?(/FROM "transfers".*WHERE.*"(inflow|outflow)_transaction_id"/) &&
        !q.include?(" IN (")
    }
    assert_equal 0, per_row_transfer, "N+1 per-row transfer queries detected (#{per_row_transfer})"
  end

  test "show delegates whole-row trade clicks to the drawer link" do
    investment_account = accounts(:investment)
    entry = entries(:trade)

    get account_url(investment_account)

    assert_response :success
    doc = Nokogiri::HTML::Document.parse(response.body)
    row = doc.at_css("turbo-frame##{dom_id(entry.entryable)} [data-controller='clickable-row']")
    drawer_link = row.at_css("a[data-clickable-row-target='link']")

    assert_equal "click->clickable-row#open", row["data-action"]
    assert_equal entry_path(entry, view_ctx: "account", is_filtered: false), drawer_link["href"]
  end

  test "compact account transfer links retain row context for drawer updates" do
    @user.update!(preferences: (@user.preferences || {}).merge(
      "preview_features_enabled" => true,
      "transactions_compact" => true,
      "transactions_group_by_date" => false
    ))
    transfer = transfers(:one)
    transfer.outflow_transaction.update!(kind: "cc_payment")
    entry = transfer.outflow_transaction.entry

    get account_url(@account, tab: "activity")

    assert_response :success
    doc = Nokogiri::HTML::Document.parse(response.body)
    drawer_link = doc.at_css("turbo-frame##{dom_id(entry)} a[data-clickable-row-target='link']")
    assert_equal transfer_path(transfer, view_ctx: "account", is_filtered: false), drawer_link["href"]

    get drawer_link["href"], headers: { "HTTP_REFERER" => transactions_url }

    assert_response :success
    assert_select "input[type='hidden'][name='view_ctx'][value='account']"
    assert_select "input[type='hidden'][name='is_filtered'][value='0']"
  end

  test "show avoids N+1 split-parent queries across paginated entries" do
    queries = capture_sql_queries { get account_url(@account) }
    assert_response :success

    # Per-row child-entry existence checks (N+1) hit entries with a single parent_entry_id
    # @split_parent_entry_ids preloads this in one batch IN query
    per_row_split = queries.count { |q|
      q.match?(/FROM "entries".*WHERE.*"parent_entry_id"/) && !q.include?(" IN (")
    }
    assert_equal 0, per_row_split, "N+1 per-row split-parent queries detected (#{per_row_split})"
  end

  test "show groups split transactions into a single split-group row when grouping is enabled" do
    @user.update!(preferences: { "show_split_grouped" => true })
    entry = create_transaction(name: "Grocery Store", amount: 100, account: @account)
    entry.split!([
      { name: "Food", amount: 60 },
      { name: "Household", amount: 40 }
    ])

    get account_url(@account)

    assert_response :success
    assert_select ".split-group", count: 1
    assert_select ".split-group" do
      assert_select "p", text: "Food", count: 0
    end
  end

  test "show renders split children as flat rows when grouping is disabled" do
    @user.update!(preferences: { "show_split_grouped" => false })
    entry = create_transaction(name: "Grocery Store", amount: 100, account: @account)
    entry.split!([
      { name: "Food", amount: 60 },
      { name: "Household", amount: 40 }
    ])

    get account_url(@account)

    assert_response :success
    assert_select ".split-group", count: 0
  end

  test "show avoids N+1 queries when loading split parents for grouped display" do
    @user.update!(preferences: { "show_split_grouped" => true })
    3.times do |i|
      entry = create_transaction(name: "Grocery Store #{i}", amount: 100, account: @account)
      entry.split!([
        { name: "Food", amount: 60 },
        { name: "Household", amount: 40 }
      ])
    end

    queries = capture_sql_queries { get account_url(@account) }
    assert_response :success

    # @split_parents loads all referenced split-parent entries in a single
    # `WHERE "entries"."id" IN (...)` query — a per-row `"id" = $1` lookup
    # would indicate the batching regressed into N+1.
    per_row_split_parent = queries.count { |q|
      q.match?(/FROM "entries".*WHERE.*"entries"\."id" = \$?\d+/) && !q.include?(" IN (")
    }
    assert_equal 0, per_row_split_parent, "N+1 per-row split-parent lookups detected (#{per_row_split_parent})"
  end

  # --- Compact view: valuations, split groups, running balance, and filters ---

  test "show renders valuations with the compact partial when compact and grouped by date" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => true))
    create_valuation(account: @account, amount: 5000)

    get account_url(@account)

    assert_response :success
    # compact_valuation renders a flex row; the full-size partial renders a grid-cols-12 row instead
    assert_select "turbo-frame[id^='valuation_']"
    assert_select "turbo-frame[id^='valuation_'] div.grid-cols-12", count: 0
    # Whole-row click parity with the compact transaction row.
    assert_select "turbo-frame[id^='valuation_'] div[data-controller='clickable-row']", minimum: 1
    assert_select "turbo-frame[id^='valuation_'] a[data-clickable-row-target='link']", minimum: 1
  end

  test "show groups split parents into a single split-group row in the compact flat (ungrouped) view" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false, "show_split_grouped" => true))
    entry = create_transaction(name: "Grocery Store", amount: 100, account: @account)
    entry.split!([
      { name: "Food", amount: 60 },
      { name: "Household", amount: 40 }
    ])

    get account_url(@account)

    assert_response :success
    assert_select ".split-group", count: 1
    # Split children should not render as orphaned rows outside the split-group wrapper
    assert_select ".split-group [id^='entry_']", minimum: 1
  end

  test "show renders split children as flat rows in the compact flat view when grouping is disabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false, "show_split_grouped" => false))
    entry = create_transaction(name: "Grocery Store", amount: 100, account: @account)
    entry.split!([
      { name: "Food", amount: 60 },
      { name: "Household", amount: 40 }
    ])

    get account_url(@account)

    assert_response :success
    assert_select ".split-group", count: 0
  end

  test "show renders the split-parent row with the compact flex layout, not the legacy grid" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false, "show_split_grouped" => true))
    entry = create_transaction(name: "Grocery Store", amount: 100, account: @account)
    entry.split!([
      { name: "Food", amount: 60 },
      { name: "Household", amount: 40 }
    ])

    get account_url(@account)

    assert_response :success
    assert_select ".split-group", count: 1
    # The split-parent row should use the same fixed-width flex shell as its
    # compact siblings, not the old grid-cols-12 layout.
    assert_select ".split-group div.grid-cols-12", count: 0
    assert_select ".split-group .flex.items-center", minimum: 1
  end

  test "show computes running balances only for compact flat (ungrouped) view" do
    @account.balances.where(date: Date.current).destroy_all
    @account.balances.create!(date: Date.current, balance: 500, currency: @account.currency, start_balance: 500, end_balance: 500)
    create_transaction(name: "Coffee", amount: 5, account: @account, date: Date.current)

    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false))
    get account_url(@account)
    assert_response :success
    assert @controller.instance_variable_get(:@running_balances).present?

    @user.update!(preferences: (@user.preferences || {}).merge("transactions_group_by_date" => true))
    get account_url(@account)
    assert_response :success
    assert_equal({}, @controller.instance_variable_get(:@running_balances))
  end

  test "show computes a distinct per-transaction running balance for same-day entries" do
    @account.balances.where(date: Date.current - 1.day).destroy_all
    @account.balances.create!(date: Date.current - 1.day, balance: 500, currency: @account.currency, start_balance: 500, end_balance: 500)

    # Two same-day transactions should NOT both show the day's closing balance —
    # each should reflect the balance immediately after that specific entry.
    entry_1 = create_transaction(name: "Coffee", amount: 100, account: @account, date: Date.current, created_at: Time.current - 2.hours)
    entry_2 = create_transaction(name: "Lunch", amount: -30, account: @account, date: Date.current, created_at: Time.current - 1.hour)

    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false))
    get account_url(@account)
    assert_response :success

    running_balances = @controller.instance_variable_get(:@running_balances)
    assert_not_equal running_balances[entry_1.id], running_balances[entry_2.id]
  end

  test "unchanged page size does not write transaction preferences" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_per_page" => 50))
    User.any_instance.expects(:update_transaction_preferences).never

    get account_url(@account, per_page: 50)
    assert_response :success

    get transactions_url(per_page: 50)
    assert_response :success
  end

  test "split child tooltips use a keyboard focusable drawer link" do
    parent = create_transaction(account: @account, amount: 100)
    parent.split!([ { name: "First Part", amount: 60, category_id: nil }, { name: "Second Part", amount: 40, category_id: nil } ])
    child = parent.child_entries.first

    [ false, true ].each do |compact|
      @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => compact, "show_split_grouped" => false))
      get account_url(@account)

      assert_response :success
      assert_select "turbo-frame##{dom_id(child)} a[aria-label=?]", I18n.t("transactions.transaction.split_child_tooltip") do
        assert_select "span[data-controller='DS--tooltip'] span[aria-describedby]"
        assert_select "span[data-controller='DS--tooltip'] button", count: 0
      end
    end
  end

  test "show filters entries by search term" do
    create_transaction(name: "Uniquely Named Coffee Shop", amount: 5, account: @account)
    create_transaction(name: "Grocery Store", amount: 40, account: @account)

    get account_url(@account, q: { search: "Uniquely Named" })

    assert_response :success
    assert_match "Uniquely Named Coffee Shop", response.body
    assert_no_match "Grocery Store", response.body
  end

  test "show filters entries by date range" do
    in_range = create_transaction(name: "In Range Entry", amount: 10, account: @account, date: 5.days.ago.to_date)
    out_of_range = create_transaction(name: "Out Of Range Entry", amount: 10, account: @account, date: 30.days.ago.to_date)

    get account_url(@account, q: { start_date: 10.days.ago.to_date.to_s, end_date: Date.current.to_s })

    assert_response :success
    assert_match in_range.name, response.body
    assert_no_match out_of_range.name, response.body
  end

  test "show filters entries by amount" do
    create_transaction(name: "Small Amount Entry", amount: 5, account: @account)
    create_transaction(name: "Big Amount Entry", amount: 500, account: @account)

    get account_url(@account, q: { amount: "100", amount_operator: "greater" })

    assert_response :success
    assert_match "Big Amount Entry", response.body
    assert_no_match "Small Amount Entry", response.body
  end

  test "show filters account activity by automatic categorization" do
    category = categories(:food_and_drink)
    matching = create_transaction(name: "Automatically Categorized Target", account: @account)
    matching.entryable.enrich_attribute(:category_id, category.id, source: "ai")
    manual = create_transaction(name: "Manually Categorized Decoy", account: @account, category: category)
    other_account = create_transaction(name: "Other Account AI Decoy", account: accounts(:credit_card))
    other_account.entryable.enrich_attribute(:category_id, category.id, source: "ai")

    [ { ai_status: [ "current" ] }, { ai_status: [ "current" ], categories: [ category.name ] } ].each do |filters|
      get account_url(@account, q: filters)

      assert_response :success
      assert_select "turbo-frame##{dom_id(matching)}"
      assert_select "turbo-frame##{dom_id(manual)}", count: 0
      assert_select "turbo-frame##{dom_id(other_account)}", count: 0

      get activity_filters_account_url(@account), params: { q: filters }, headers: { "Turbo-Frame" => "account-activity-filter-menu" }

      assert_response :success
      assert_select "#transaction-filters-menu button[data-id='ai_filter']", count: 1
    end
  end

  test "show filters entries by category" do
    category = categories(:food_and_drink)
    matching = create_transaction(name: "Categorized Entry", amount: 10, account: @account, category: category)
    non_matching = create_transaction(name: "Uncategorized Entry", amount: 10, account: @account)

    get account_url(@account, q: { categories: [ category.name ] })

    assert_response :success
    assert_match matching.name, response.body
    assert_no_match non_matching.name, response.body
  end

  test "show filters entries by category on a disabled account" do
    category = categories(:food_and_drink)
    matching = create_transaction(name: "Disabled Categorized Entry", amount: 10, account: @account, category: category)
    non_matching = create_transaction(name: "Disabled Uncategorized Entry", amount: 10, account: @account)
    @account.disable!

    get account_url(@account, q: { categories: [ category.name ] })

    assert_response :success
    assert_match matching.name, response.body
    assert_no_match non_matching.name, response.body
  end

  test "show filters entries by status" do
    confirmed = create_transaction(name: "Confirmed Status Entry", amount: 10, account: @account)
    pending_entry = create_transaction(name: "Pending Status Entry", amount: 10, account: @account)
    pending_entry.entryable.update!(extra: { "plaid" => { "pending" => true } })

    get account_url(@account, q: { status: [ "confirmed" ] })

    assert_response :success
    assert_match confirmed.name, response.body
    assert_no_match pending_entry.name, response.body
  end

  test "show filters entries by merchant" do
    merchant = @account.family.merchants.create!(name: "Unique Test Merchant")
    matching = create_transaction(name: "Merchant Filter Entry", amount: 10, account: @account, merchant: merchant)
    non_matching = create_transaction(name: "No Merchant Filter Entry", amount: 10, account: @account)

    get account_url(@account, q: { merchants: [ merchant.name ] })

    assert_response :success
    assert_match matching.name, response.body
    assert_no_match non_matching.name, response.body
  end

  test "show filters entries by tag" do
    tag = @account.family.tags.create!(name: "Unique Test Tag")
    matching = create_transaction(name: "Tagged Filter Entry", amount: 10, account: @account)
    matching.entryable.update!(tag_ids: [ tag.id ])
    non_matching = create_transaction(name: "Untagged Filter Entry", amount: 10, account: @account)

    get account_url(@account, q: { tags: [ tag.name ] })

    assert_response :success
    assert_match matching.name, response.body
    assert_no_match non_matching.name, response.body
  end

  test "show filters entries by type" do
    expense = create_transaction(name: "Expense Type Entry", amount: 100, account: @account)
    income = create_transaction(name: "Income Type Entry", amount: -100, account: @account)

    get account_url(@account, q: { types: [ "income" ] })

    assert_response :success
    assert_match income.name, response.body
    assert_no_match expense.name, response.body
  end

  test "show lazily loads statement tab data unless statements tab is active" do
    AccountStatement::Coverage.expects(:for_year).never
    AccountStatement.expects(:reconciliation_statuses_for).never

    get account_url(@account)

    assert_response :success
    assert_select "select[name='statement_year']", count: 0
    statements_path = account_path(@account, tab: "statements")
    assert_select "turbo-frame[src='#{statements_path}']"
  end

  test "statements tab links escape turbo frame for full-page navigation" do
    # Upload a statement to ensure table rows render
    statement = AccountStatement.create_from_upload!(
      family: @account.family,
      file: uploaded_file(
        filename: "test.pdf",
        content_type: "application/pdf",
        content: "%PDF-1.4 test content"
      ),
      account: @account
    )


    get account_url(@account, tab: "statements")

    assert_response :success

    # Inbox link escapes frame
    assert_select "a[href='#{account_statements_path}'][data-turbo-frame='_top']"

    # Statement filename link escapes frame
    assert_select "a[data-turbo-frame='_top']", text: statement.filename

    # Eye/view icon escapes frame and opens in new tab
    assert_select "a[target='_blank'][data-turbo-frame='_top'][aria-label='#{I18n.t("account_statements.table.view")}']"

    # Edit icon escapes frame
    assert_select "a[href='#{account_statement_path(statement)}'][data-turbo-frame='_top'][aria-label='#{I18n.t("account_statements.table.edit")}']"

    # Unlink button escapes frame
    assert_select "form[action='#{unlink_account_statement_path(statement)}'][data-turbo-frame='_top'] button"
  end

  test "statements tab shows coverage and upload for statement managers with account write access" do
    get account_url(@account, tab: "statements")

    assert_response :success
    assert_select "input[type=file][accept='.pdf,.csv,.xlsx']"
    assert_select "select[name='statement_year']"
    assert_select "p", text: I18n.l(Date.current.prev_month.beginning_of_month, format: "%b %Y")
  end

  # Paging the activity feed is a frame request for the entries frame only;
  # Turbo throws the chart away, so its comparison line is not built for it.
  test "an activity feed page leaves out the net contributions comparison" do
    account = accounts(:investment)

    get account_url(account, chart_view: "balance")
    assert_select "[data-time-series-chart-comparison-value]", count: 1

    get account_url(account, chart_view: "balance", page: 2), headers: { "Turbo-Frame" => dom_id(account, :entries) }
    assert_response :success
    assert_select "[data-time-series-chart-comparison-value]", count: 0
  end

  test "statements tab lazy frame returns matching frame content" do
    frame_id = dom_id(@account, :statements_tab)

    get account_url(@account, tab: "statements"), headers: { "Turbo-Frame" => frame_id }

    assert_response :success
    assert_select "turbo-frame##{frame_id}", count: 1
    assert_select "select[name='statement_year']"
    assert_select "turbo-frame##{dom_id(@account, :container)}", count: 0
  end

  test "statements tab lists statements by period" do
    statements = [ Date.new(2024, 2, 1), Date.new(2024, 4, 1), Date.new(2024, 3, 1) ].map do |month|
      statement = AccountStatement.create_from_upload!(
        family: @account.family,
        account: @account,
        file: uploaded_file(filename: "statement_#{month}.csv", content_type: "text/csv", content: "date,amount\n#{month},1\n")
      )
      statement.update!(period_start_on: month, period_end_on: month.end_of_month)
      statement
    end

    get account_url(@account, tab: "statements")

    assert_response :success
    assert_equal statements.sort_by(&:period_end_on).reverse.map { |statement| dom_id(statement) },
                 css_select("tr[id^='account_statement_']").map { |row| row["id"] }
  end

  test "statements tab filters historical coverage by year" do
    account = Account.create!(
      family: @user.family,
      owner: @user,
      name: "Historical Checking",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )
    statement = AccountStatement.create_from_upload!(
      family: @user.family,
      account: account,
      file: uploaded_file(filename: "historical.csv", content_type: "text/csv")
    )
    statement.update!(period_start_on: Date.new(2024, 2, 1), period_end_on: Date.new(2024, 2, 29))

    travel_to Date.new(2026, 5, 6) do
      get account_url(account, tab: "statements")

      assert_response :success
      assert_select "select[name='statement_year'] option[selected='selected']", text: "2026"
      assert_select "p", text: "May 2026"
      assert_select "p", text: "Not expected"

      get account_url(account, tab: "statements", statement_year: 2024)

      assert_response :success
      assert_select "select[name='statement_year'] option[selected='selected']", text: "2024"
      assert_select "p", text: "Jan 2024"
      assert_select "p", text: "Feb 2024"
      assert_select "p", text: "Covered"
      assert_select "p", text: "Missing"
      assert_select "p", text: "Not expected"
    end
  end

  test "statements tab hides upload for read only account access" do
    sign_in users(:family_member)

    get account_url(accounts(:credit_card), tab: "statements")

    assert_response :success
    assert_select "input[type=file]", count: 0
  end

  test "credit card page offers an overview tab" do
    sign_in users(:family_admin)

    get account_url(accounts(:credit_card))

    assert_response :success
    assert_select "[role=tab][data-id=overview]"
    assert_select "[role=tabpanel][data-id=overview]"
  end

  test "credit card overview renders the statement cycle" do
    sign_in users(:family_admin)
    card = accounts(:credit_card).credit_card
    card.update!(statement_close_day: 25, due_day: 5, minimum_payment: 25)
    accounts(:credit_card).entries.create!(
      name: "Cycle charge",
      date: Date.current.beginning_of_month + 9.days,
      amount: 100,
      currency: "USD",
      entryable: Transaction.new
    )

    materialize_balances(accounts(:credit_card))
    get account_url(accounts(:credit_card), tab: "overview")

    assert_response :success
    assert_match I18n.t("credit_cards.tabs.overview.statement_balance"), response.body
  end

  test "credit card overview shows how much of the credit limit is in use" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.update!(balance: 533.10)
    account.credit_card.update!(credit_limit: 6000, statement_close_day: nil, due_day: nil)

    get account_url(account, tab: "overview")

    assert_response :success
    assert_select "h4", text: I18n.t("credit_cards.tabs.overview.credit_limit"), count: 1
    limit_card = css_select("h4").find { |h4| h4.text.strip == I18n.t("credit_cards.tabs.overview.credit_limit") }.parent
    assert_equal "$6,000.00", limit_card.at_css("p > span.privacy-sensitive").text.strip
    assert_equal I18n.t("credit_cards.tabs.overview.utilization", percent: "8.9%"),
      limit_card.at_css("span.privacy-sensitive.text-secondary").text.strip
  end

  test "credit card overview shows the credit limit beside a configured statement cycle" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(credit_limit: 6000, statement_close_day: 25, due_day: 5)
    materialize_balances(account)
    # Materializing writes the balance the entries come to; set the one under test after it.
    account.update!(balance: 533.10)

    get account_url(account, tab: "overview")

    assert_response :success
    # With a cycle the limit sits in the hero beside the statement, not in a card of its own
    assert_select "h4", text: I18n.t("credit_cards.tabs.overview.credit_limit"), count: 0
    assert_select "[data-testid='credit-card-hero'] [data-testid='credit-limit-use']", count: 1 do
      assert_select ".privacy-sensitive [role=progressbar][aria-label=?]", I18n.t("credit_cards.tabs.overview.utilization", percent: "8.9%")
      assert_select "p", text: I18n.t("credit_cards.tabs.overview.credit_left", amount: "$5,466.90")
      assert_select "p", text: I18n.t("credit_cards.tabs.overview.of_limit", limit: "$6,000.00")
    end
    assert_select "dt", text: I18n.t("credit_cards.tabs.overview.statement_balance"), count: 1
  end

  test "credit card overview has no credit limit card without a limit" do
    sign_in users(:family_admin)
    accounts(:credit_card).credit_card.update!(credit_limit: nil, statement_close_day: 25, due_day: 5)

    materialize_balances(accounts(:credit_card))
    get account_url(accounts(:credit_card), tab: "overview")

    assert_response :success
    assert_select "h4", text: I18n.t("credit_cards.tabs.overview.credit_limit"), count: 0
    assert_select "[data-testid='credit-limit-use']", count: 0
  end

  # August's 1,000 was carried past its 25 Sep due date, so October accrues
  # interest however September's 600 is paid; September is paid on time.
  test "credit card overview leads a settled bill with the next statement and says why interest is charged" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 31, due_day: 25, apr: 18, minimum_payment: nil, credit_limit: nil)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(name: "August charge", date: Date.new(2026, 8, 15), amount: 1000, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Part payment", date: Date.new(2026, 9, 20), amount: -400, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "September payment", date: Date.new(2026, 10, 20), amount: -600, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)
      summary = account.credit_card.statement_summary(as_of: Date.current, viewer: users(:family_admin))

      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='credit-card-hero']", count: 1 do
        assert_select "h4", text: I18n.t("credit_cards.tabs.overview.next_statement")
        assert_select "[data-testid='next-statement']", text: I18n.t("credit_cards.tabs.overview.forecast_amount", amount: summary.forecast.format)
        assert_select "[data-testid='forecast-interest']", text: I18n.t("credit_cards.tabs.overview.forecast_includes_interest", amount: summary.interest_to_close.format)
        # The interest still to come by the close is not owed today
        assert summary.interest_to_close.positive?
        assert_select "[data-testid='cycle-timeline'] li", count: 4
        assert_select "[data-testid='cycle-timeline'] li", text: /#{Regexp.escape(I18n.t("credit_cards.tabs.overview.timeline_owed", amount: "$0.00"))}/, count: 1
      end
      assert_select "[data-testid='residual-interest-alert'].privacy-sensitive",
                    text: I18n.t("credit_cards.tabs.overview.residual_alert",
                                 date: I18n.l(Date.new(2026, 8, 31), format: :long),
                                 so_far: summary.estimated_interest.format,
                                 by_close: summary.interest_to_close.format,
                                 close: I18n.l(Date.new(2026, 10, 31), format: :long))

      # The bill card names the statement's own balance, not what is left of it
      bill_card = Nokogiri::HTML(response.body).css("[data-testid=credit-card-summary-grid] > section:first-child").first
      rows = bill_card.css("dl > div").to_h { |row| [ row.at_css("dt").text.strip, row.at_css("dd").text.strip ] }
      assert_equal "$600.00", rows[I18n.t("credit_cards.tabs.overview.statement_balance")]
      assert_equal "$0.00", rows[I18n.t("credit_cards.tabs.overview.still_owed")]
      assert_includes bill_card.text, I18n.t("credit_cards.tabs.overview.status_paid")
    end
  end

  # Without a due date, August counts as carried because September closed
  # before it was paid in full, so that is what the alert says.
  test "credit card overview claims no missed due date when none is set" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 31, due_day: nil, due_days_after_close: nil, apr: 18, minimum_payment: nil, credit_limit: nil)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(name: "August charge", date: Date.new(2026, 8, 15), amount: 1000, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Part payment", date: Date.new(2026, 9, 20), amount: -400, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      alert = css_select("[data-testid='residual-interest-alert']").sole.text
      assert_includes alert, I18n.l(Date.new(2026, 8, 31), format: :long)
      assert_not_includes alert, "was not paid in full by its due date"
    end
  end

  # A close day with neither a due day nor a due offset has no due date to
  # quote, but what is left of the closed statement still leads the tab.
  test "credit card overview leads with an owed statement when no due date is set" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: nil, apr: nil, minimum_payment: nil)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 300, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "New charge", date: Date.new(2026, 10, 12), amount: 45, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='credit-card-hero']", count: 1 do
        assert_select "h4", text: I18n.t("credit_cards.tabs.overview.statement_to_pay")
        assert_select "p.text-2xl", text: "$300.00"
        assert_select "p", text: /\ADue /, count: 0
      end
    end
  end

  test "credit card overview raises no interest alert for a cycle in grace or without an APR" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 31, due_day: 25, apr: 18, minimum_payment: nil)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(name: "August charge", date: Date.new(2026, 8, 15), amount: 1000, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "August payment", date: Date.new(2026, 9, 20), amount: -1000, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "September charge", date: Date.new(2026, 9, 22), amount: 600, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "September payment", date: Date.new(2026, 10, 20), amount: -600, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "October charge", date: Date.new(2026, 10, 25), amount: 100, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      assert_select "[data-testid='next-statement']", text: I18n.t("credit_cards.tabs.overview.forecast_amount", amount: "$100.00")
      assert_select "[data-testid='forecast-interest']", count: 0
      assert_select "[data-testid='residual-interest-alert']", count: 0

      account.credit_card.update!(apr: nil)
      get account_url(account, tab: "overview")
      assert_select "[data-testid='residual-interest-alert']", count: 0
      assert_select "[data-testid='credit-card-rates']", count: 0
    end
  end

  test "credit card overview has nothing to pay and no cycle line while the card is in credit" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: nil, minimum_payment: nil)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 100, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Overpayment", date: Date.new(2026, 10, 12), amount: -250, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      assert_select "[data-testid='credit-card-hero'] p.text-2xl", text: I18n.t("credit_cards.tabs.overview.nothing_to_pay")
      assert_select "[data-testid='cycle-timeline']", count: 0
      assert_select "[data-testid='next-statement']", count: 0
    end
  end

  test "credit card overview has nothing to pay while a closed credit covers the new charges" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: nil, minimum_payment: nil)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(name: "Overpayment", date: Date.new(2026, 10, 5), amount: -200, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Cycle charge", date: Date.new(2026, 10, 15), amount: 100, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      summary = account.credit_card.statement_summary(as_of: Date.current, viewer: users(:family_admin))
      assert summary.accrued.positive?
      refute summary.forecast.positive?
      assert_select "[data-testid='credit-card-hero'] p.text-2xl", text: I18n.t("credit_cards.tabs.overview.nothing_to_pay")
      closes = I18n.t("credit_cards.tabs.overview.closes_on_days", date: I18n.l(Date.new(2026, 11, 10), format: :long), count: 11)
      assert_select "[data-testid='credit-card-hero'] p", text: closes, count: 0
      assert_select "[data-testid='cycle-timeline']", count: 0
    end
  end

  # Without an APR the forecast waits on current balance records. While a
  # charge sits after them, what this cycle owes so far is not the next
  # statement, so the hero says the statement is unknown.
  test "credit card overview shows an unknown next statement while the records are behind" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: nil, minimum_payment: nil)

    travel_to Date.new(2026, 10, 14) do
      account.entries.create!(name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 300, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Statement payment", date: Date.new(2026, 10, 12), amount: -300, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "New charge", date: Date.new(2026, 10, 13), amount: 45, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)
    end

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(name: "Imported charge", date: Date.new(2026, 10, 16), amount: 20, currency: "USD", entryable: Transaction.new)
      summary = account.credit_card.statement_summary(as_of: Date.current, viewer: users(:family_admin))
      assert_nil summary.forecast
      # The records end before the 20 charge, so this cycle reads 45, not 65
      assert_equal Money.new(45, "USD"), summary.accrued

      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='credit-card-hero']", count: 1 do
        assert_select "h4", text: I18n.t("credit_cards.tabs.overview.next_statement")
        assert_select "p.text-2xl", text: I18n.t("credit_cards.tabs.overview.unknown")
        assert_select "p.text-2xl", text: "$45.00", count: 0
      end
      cycle_card = Nokogiri::HTML(response.body).css("[data-testid=credit-card-summary-grid] > section:last-child").first
      rows = cycle_card.css("dl > div").to_h { |row| [ row.at_css("dt").text.strip, row.at_css("dd").text.strip ] }
      assert_equal "$45.00", rows[I18n.t("credit_cards.tabs.overview.since_last_statement")]
    end
  end

  # The records end at a 100 credit, before a 200 charge that turns it into a
  # 100 bill, so a credit in them does not mean there is nothing to pay.
  test "credit card overview shows an unknown next statement when a credit's records are behind" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: nil, minimum_payment: nil)

    travel_to Date.new(2026, 10, 14) do
      account.entries.create!(name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 100, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Overpayment", date: Date.new(2026, 10, 12), amount: -200, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)
    end

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(name: "Imported charge", date: Date.new(2026, 10, 16), amount: 200, currency: "USD", entryable: Transaction.new)
      summary = account.credit_card.statement_summary(as_of: Date.current, viewer: users(:family_admin))
      assert_nil summary.forecast
      assert summary.accrued.negative?

      get account_url(account, tab: "overview")
      closes = I18n.t("credit_cards.tabs.overview.closes_on_days", date: I18n.l(Date.new(2026, 11, 10), format: :long), count: 25)
      assert_select "[data-testid='credit-card-hero']" do
        assert_select "p.text-2xl", text: I18n.t("credit_cards.tabs.overview.unknown")
        assert_select "p", text: closes
      end

      materialize_balances(account)
      get account_url(account, tab: "overview")
      assert_select "[data-testid='credit-card-hero'] p.text-2xl", text: I18n.t("credit_cards.tabs.overview.forecast_amount", amount: "$100.00")
    end
  end

  # A 200 credit on the closed statement and 300 charged since: 100 is owed.
  test "credit card timeline counts a closed credit in what is owed today" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: nil, minimum_payment: nil)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(name: "Overpayment", date: Date.new(2026, 10, 5), amount: -200, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Cycle charge", date: Date.new(2026, 10, 15), amount: 300, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      owed = css_select("[data-testid='cycle-timeline'] li")[1].css("span").last
      assert_equal I18n.t("credit_cards.tabs.overview.timeline_owed", amount: "$100.00"), owed.text.strip
    end
  end

  # September's 1,000 still sets the deadline when October's bill is covered,
  # so the pill on October's card reads October's own figures.
  test "credit card overview marks the last statement by its own payments" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45, apr: nil, minimum_payment: nil)
    upload_card_statement(account, period_end_on: Date.new(2026, 9, 10), closing_balance: 1000)
    october = upload_card_statement(account, period_end_on: Date.new(2026, 10, 10), closing_balance: 100)
    account.entries.create!(name: "Payment", date: Date.new(2026, 10, 20), amount: -200, currency: "USD", entryable: Transaction.new)
    paid = I18n.t("credit_cards.tabs.overview.status_paid")
    partial = I18n.t("credit_cards.tabs.overview.status_partial")
    bill_card = "[data-testid='credit-card-summary-grid'] > section:first-child"

    travel_to Date.new(2026, 10, 24) do
      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_select "[data-testid='credit-card-hero'] p.text-2xl", text: "$800.00"
      assert_select "#{bill_card} span", text: paid
      assert_select "#{bill_card} span", text: partial, count: 0

      october.update!(closing_balance: 500)
      get account_url(account, tab: "overview")
      assert_select "#{bill_card} span", text: partial
      assert_select "#{bill_card} span", text: paid, count: 0
    end

    # September is overdue from 26 Oct; October, due 24 Nov, is not
    travel_to Date.new(2026, 10, 26) do
      get account_url(account, tab: "overview")
      assert_select "[data-testid='credit-card-hero'] p.text-destructive", count: 1
      assert_select "#{bill_card} span", text: partial
    end
  end

  test "credit card overview masks the grace line in privacy mode" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 12, minimum_payment: nil)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(name: "Old charge", date: Date.new(2026, 9, 20), amount: 1200, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      assert_select "[data-testid='grace-line']", text: /\$1,200\.00/, count: 1
      assert_unmasked_amounts_absent
    end
  end

  # The warning under the cards has three wordings, each with an amount.
  test "credit card overview masks the minimum payment warning in privacy mode" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45, apr: 12, minimum_payment: 25)
    upload_card_statement(account, period_end_on: Date.new(2026, 9, 10), closing_balance: 1000)
    upload_card_statement(account, period_end_on: Date.new(2026, 10, 10), closing_balance: 500)
    scope = "credit_cards.tabs.overview"

    travel_to Date.new(2026, 10, 26) do
      materialize_balances(account)
      get account_url(account, tab: "overview")
      assert_includes response.body, I18n.t("above_minimum", scope: scope, balance: "$500.00", minimum: "$25.00")
      assert_unmasked_amounts_absent

      account.entries.create!(name: "Payment", date: Date.new(2026, 10, 20), amount: -200, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)
      get account_url(account, tab: "overview")
      assert_includes response.body, I18n.t("earlier_unpaid_after_due_date", scope: scope, remaining: "$800.00", date: I18n.l(Date.new(2026, 10, 25), format: :long))
      assert_unmasked_amounts_absent
    end

    travel_to Date.new(2026, 10, 24) do
      get account_url(account, tab: "overview")
      assert_includes response.body, I18n.t("unpaid_after_payment", scope: scope, remaining: "$300.00")
      assert_unmasked_amounts_absent
    end
  end

  test "credit card overview shows the real use of the limit when over it" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(credit_limit: 6000, statement_close_day: 25, due_day: 5)
    materialize_balances(account)
    account.update!(balance: 6600)

    get account_url(account, tab: "overview")

    assert_select "[data-testid='credit-limit-use'] p.text-destructive.privacy-sensitive",
      text: I18n.t("credit_cards.tabs.overview.utilization", percent: "110%")
  end

  test "credit card overview shows the intro rate, when it ends and the rate after" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 0,
                                after_intro_apr: 22.9, intro_apr_expires_on: Date.new(2027, 1, 5))

    travel_to Date.new(2026, 12, 6) do
      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='apr-value']", text: "0.000%"
      assert_select "[data-testid='intro-apr']", text: /Until #{Regexp.escape(I18n.l(Date.new(2027, 1, 5), format: :long))} \(30 days\), then 22\.900%/
    end

    travel_to Date.new(2027, 1, 5) do
      get account_url(account, tab: "overview")

      assert_select "[data-testid='apr-value']", text: "22.900%"
      assert_select "[data-testid='intro-apr']", count: 0
    end
  end

  test "credit card overview forecasts the next statement and says how to owe no interest" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 12, minimum_payment: nil)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(name: "Old charge", date: Date.new(2026, 9, 20), amount: 1200, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "New charge", date: Date.new(2026, 10, 12), amount: 412, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      assert_select "[data-testid='next-statement']",
                    text: I18n.t("credit_cards.tabs.overview.next_statement_forecast", amount: "$1,628.29", date: I18n.l(Date.new(2026, 11, 26), format: :long))
      assert_select "[data-testid='next-statement']", text: /Assumes/, count: 0
      assert_select "[data-testid='grace-line']", text: /\$1,200\.00.*#{Regexp.escape(I18n.l(Date.new(2026, 10, 26), format: :long))}/m

      account.credit_card.update!(apr: nil)
      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", count: 0

      account.credit_card.update!(apr: 12)
      account.entries.create!(name: "Payment", date: Date.new(2026, 10, 14), amount: -1200, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)
      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", count: 0
      assert_select "[data-testid='next-statement']", text: /\$412\.00/
    end
  end

  # The forecast is the statement if nothing more is paid, so it carries the
  # open cycle's interest before the due date as well as after it.
  test "credit card overview forecasts the same unpaid statement on the due date and after it" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 12, minimum_payment: nil)
    plain = I18n.t("credit_cards.tabs.overview.next_statement_forecast", amount: "$1,628.29", date: I18n.l(Date.new(2026, 11, 26), format: :long))

    travel_to Date.new(2026, 10, 26) do
      account.entries.create!(name: "Old charge", date: Date.new(2026, 9, 20), amount: 1200, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "New charge", date: Date.new(2026, 10, 12), amount: 412, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")
      assert_select "[data-testid='next-statement']", text: plain
    end

    travel_to Date.new(2026, 10, 27) do
      get account_url(account, tab: "overview")
      assert_select "[data-testid='next-statement']", text: plain
    end
  end

  test "credit card overview shows the grace line on the due day and not the day after" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 12, minimum_payment: nil)

    travel_to Date.new(2026, 10, 26) do
      account.entries.create!(name: "Old charge", date: Date.new(2026, 9, 20), amount: 1200, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "New charge", date: Date.new(2026, 10, 12), amount: 412, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", count: 1
    end

    travel_to Date.new(2026, 10, 27) do
      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", count: 0
    end
  end

  # August's 1,000 was carried, so October accrues interest however
  # September's 600 is paid by its 25 Oct due date: no grace to promise.
  test "credit card overview shows no grace line in a residual interest cycle" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 31, due_day: 25, apr: 18, minimum_payment: nil)

    travel_to Date.new(2026, 10, 10) do
      account.entries.create!(name: "August charge", date: Date.new(2026, 8, 15), amount: 1000, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Part payment", date: Date.new(2026, 9, 20), amount: -400, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")
      assert_response :success
      assert_select "[data-testid='next-statement']", count: 1
      assert_select "[data-testid='grace-line']", count: 0
    end
  end

  # The same residual cycle, with a charge imported after the balance records
  # were last built: the interest is unknown, so neither is the grace.
  test "credit card overview shows no grace line while the interest is unknown" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 31, due_day: 25, apr: 18, minimum_payment: nil)

    travel_to Date.new(2026, 10, 5) do
      account.entries.create!(name: "August charge", date: Date.new(2026, 8, 15), amount: 1000, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Part payment", date: Date.new(2026, 9, 20), amount: -400, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)
    end

    travel_to Date.new(2026, 10, 10) do
      account.entries.create!(name: "Imported charge", date: Date.new(2026, 10, 10), amount: 50, currency: "USD", entryable: Transaction.new)
      assert_operator account.balances.maximum(:date), :<, Date.new(2026, 10, 10)

      get account_url(account, tab: "overview")
      assert_response :success
      assert_select "[data-testid='grace-line']", count: 0
    end
  end

  # An accruing cycle, where paying the 1,200 by 26 Oct would keep the new
  # purchases free, but the records end before a charge in the cycle, so the
  # grace cannot be read from them.
  test "credit card overview shows no grace line in an accruing cycle while the records are behind" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 12, minimum_payment: nil)

    travel_to Date.new(2026, 10, 14) do
      account.entries.create!(name: "Old charge", date: Date.new(2026, 9, 20), amount: 1200, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "New charge", date: Date.new(2026, 10, 12), amount: 412, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)
    end

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(name: "Imported charge", date: Date.new(2026, 10, 16), amount: 50, currency: "USD", entryable: Transaction.new)
      assert_operator account.balances.maximum(:date), :<, Date.new(2026, 10, 16)

      get account_url(account, tab: "overview")
      assert_response :success
      assert_select "[data-testid='grace-line']", count: 0
    end
  end

  # An 800 bill and a balance update 200 below it since the close: a credit
  # toward the next statement, which still comes to 600.
  test "credit card overview forecasts the next statement beside a credit toward it" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 16, due_day: 6, apr: nil, minimum_payment: nil)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(name: "Old charge", date: Date.new(2026, 10, 1), amount: 800, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Balance update", date: Date.new(2026, 10, 25), amount: 600, currency: "USD", entryable: Valuation.new(kind: "reconciliation"))
      materialize_balances(account)

      get account_url(account, tab: "overview")
      assert_select "p", text: I18n.t("credit_cards.tabs.overview.credit_toward_next")
      # The 800 bill is still owed, so it leads; the statement after it sits with the cycle.
      assert_select "[data-testid='credit-card-hero'] p.text-2xl", text: "$800.00"
      assert_select "[data-testid='credit-card-summary-grid'] [data-testid='next-statement']",
                    text: I18n.t("credit_cards.tabs.overview.next_statement_forecast", amount: "$600.00", date: I18n.l(Date.new(2026, 12, 6), format: :long))

      account.entries.create!(name: "Payment", date: Date.new(2026, 10, 28), amount: -700, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)
      get account_url(account, tab: "overview")
      assert_select "p", text: I18n.t("credit_cards.tabs.overview.credit_toward_next")
      assert_select "[data-testid='next-statement']", { count: 0 }, "a forecast of a credit is not shown"
    end
  end

  # The open cycle 11 Oct - 10 Nov owes interest if the rate is above 0% today
  # or by the 10 Nov close, so a 0% intro that ends by then still needs the line.
  test "credit card overview shows the grace line when the rate is above 0% today or by the next close" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    card = account.credit_card
    card.update!(statement_close_day: 10, due_day: 26, apr: 0, after_intro_apr: 18,
                 intro_apr_expires_on: Date.new(2026, 11, 10), minimum_payment: nil)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(name: "Old charge", date: Date.new(2026, 9, 20), amount: 1200, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "New charge", date: Date.new(2026, 10, 12), amount: 412, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", count: 1

      card.update!(intro_apr_expires_on: Date.new(2026, 11, 11))
      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", count: 0

      card.update!(intro_apr_expires_on: Date.new(2026, 10, 1))
      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", { count: 1 }, "an expired 0% intro charges the step-up rate"

      card.update!(apr: 12, after_intro_apr: 0, intro_apr_expires_on: Date.new(2026, 10, 20))
      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", { count: 1 }, "days before a step down to 0% still owe interest"

      card.update!(apr: nil, after_intro_apr: nil, intro_apr_expires_on: nil)
      get account_url(account, tab: "overview")
      assert_select "[data-testid='grace-line']", { count: 0 }, "no interest is worked out without an APR"
    end
  end

  test "credit card overview hides the APR card when APR is blank" do
    sign_in users(:family_admin)
    accounts(:credit_card).credit_card.update!(statement_close_day: 25, due_day: 5, apr: nil, minimum_payment: nil)

    materialize_balances(accounts(:credit_card))
    get account_url(accounts(:credit_card), tab: "overview")

    assert_response :success
    assert_select "[data-testid='credit-card-rates']", count: 0
    assert_select "[data-testid='credit-card-summary-grid']", count: 1
  end

  test "credit card overview shows the APR card when APR is present" do
    sign_in users(:family_admin)
    accounts(:credit_card).credit_card.update!(statement_close_day: 25, due_day: 5, apr: 18.99, minimum_payment: nil)

    materialize_balances(accounts(:credit_card))
    get account_url(accounts(:credit_card), tab: "overview")

    assert_response :success
    assert_select "[data-testid='credit-card-rates']", count: 1 do
      assert_select "dt", text: I18n.t("credit_cards.tabs.overview.annual_percentage_rate")
      assert_select "[data-testid='apr-value']", text: "18.990%"
    end
  end

  test "credit card overview shows what the cycle costs if the statement is not paid by its due date" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 12, minimum_payment: nil)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 1200, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match I18n.t("credit_cards.tabs.overview.estimated_interest_label"), response.body
      assert_match "$2.37 if not paid in full by Oct 26, 2026", response.body
      # 12% / 365, the rate the interest line uses.
      assert_match I18n.t("credit_cards.tabs.overview.daily_rate_label"), response.body
      assert_match "0.03288%", response.body
      assert_no_match "Monthly rate", response.body
      I18n.available_locales.each do |locale|
        refute I18n.exists?("credit_cards.tabs.overview.monthly_rate_label", locale), "#{locale} still has the monthly rate label"
      end
      assert_no_match "1.000%", response.body
    end
  end

  test "credit card overview shows the daily rate on the card's interest basis" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 12, minimum_payment: nil, day_count_convention: "actual_360")

    materialize_balances(account)
    get account_url(account, tab: "overview")

    assert_response :success
    assert_match "0.03333%", response.body
    assert_no_match "0.03288%", response.body
  end

  test "credit card overview dates the interest by the closed statement's due date after a late payment" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 12, minimum_payment: nil)

    travel_to Date.new(2026, 11, 2) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 1200, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Late payment", date: Date.new(2026, 10, 28), amount: -1200, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      # 1,200 over 11-28 Oct: 1,200 x 18 x 0.12 / 365 = 7.10. The bill is
      # settled, so the next due date (26 Nov) is the one the tab shows
      # elsewhere; grace turned on 26 Oct.
      assert_response :success
      assert_match "$7.10, not paid in full by Oct 26, 2026", response.body
    end
  end

  test "credit card overview says interest is unknown while balances are updating" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, apr: 18)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 1000, currency: "USD",
        entryable: Transaction.new
      )
      # The records run to 15 Oct, so the backdated entry below is inside them.
      account.entries.create!(
        name: "Recent charge", date: Date.new(2026, 10, 15), amount: 100, currency: "USD",
        entryable: Transaction.new
      )
      materialize_balances(account)

      get account_url(account, tab: "overview")
      assert_response :success
      assert_select "[data-testid=interest-awaiting-sync]", count: 0

      entry = account.entries.create!(
        name: "Backdated charge", date: Date.new(2026, 10, 12), amount: 500, currency: "USD",
        entryable: Transaction.new
      )
      entry.sync_account_later

      get account_url(account, tab: "overview")
      assert_select "[data-testid=interest-awaiting-sync]", text: I18n.t("credit_cards.tabs.overview.interest_awaiting_sync")

      account.syncs.incomplete.sole.perform

      get account_url(account, tab: "overview")
      assert_select "[data-testid=interest-awaiting-sync]", count: 0
    end
  end

  test "credit card overview labels interest left by an earlier carried statement" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 31, due_day: 25, apr: 18, minimum_payment: nil)

    travel_to Date.new(2026, 10, 30) do
      [ [ Date.new(2026, 8, 15), 1000 ], [ Date.new(2026, 9, 20), -400 ], [ Date.new(2026, 10, 20), -600 ] ].each do |date, amount|
        account.entries.create!(name: "Cycle entry", date: date, amount: amount, currency: "USD", entryable: Transaction.new)
      end

      materialize_balances(account)
      get account_url(account, tab: "overview")

      # September's statement was paid in full, so paying it cannot remove this
      assert_response :success
      assert_match I18n.t("credit_cards.tabs.overview.interest_residual", amount: "$5.92"), response.body
      assert_no_match "if not paid in full by", response.body
    end
  end

  test "credit card overview quotes the percentage minimum in the statement card and the warning" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment: 100,
                                minimum_payment_percent: 2, minimum_payment_floor: 20)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 2242.12, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='statement-minimum']", text: /\$44\.84/
      assert_select "[data-testid='statement-minimum'] > dt", text: I18n.t("credit_cards.tabs.overview.minimum_label")
      assert_match "This statement came to $2,242.12, above the $44.84 minimum", response.body
      assert_no_match "$100.00 minimum", response.body
    end
  end

  test "credit card overview has no minimum warning once the statement is paid" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment_percent: 2, minimum_payment_floor: 20)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 2242.12, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Card payment", date: Date.new(2026, 10, 12), amount: -2242.12, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match I18n.t("credit_cards.tabs.overview.status_paid"), response.body
      assert_select "[data-testid='statement-minimum']", text: /\$44\.84/
      assert_no_match "above the $44.84 minimum", response.body
    end
  end

  test "credit card overview names the unpaid amount once part of the statement is paid" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment_percent: 2, minimum_payment_floor: 20)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 2242.12, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Card payment", date: Date.new(2026, 10, 12), amount: -2000, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match "$242.12 of this statement is still unpaid. Interest is charged on it at this APR if it is not paid in full by the due date.", response.body
      assert_no_match "This statement came to", response.body
    end
  end

  test "credit card overview says the unpaid amount is accruing once its due date has passed" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment_percent: 2, minimum_payment_floor: 20)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 2242.12, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Card payment", date: Date.new(2026, 10, 12), amount: -2000, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match "$242.12 of this statement is still unpaid and is charged interest at this APR.", response.body
      assert_no_match "if it is not paid in full by the due date", response.body
    end
  end

  # A 45-day offset leaves September's bill (1,000, due 25 Oct) open after the
  # 10 Oct close. Once it is past due, the warning names that bill and what is
  # left of it, not the October statement.
  test "credit card overview names the earlier statement when it is the overdue bill" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45, minimum_payment_percent: 2, minimum_payment_floor: 20)
    account.entries.create!(name: "September charge", date: Date.new(2026, 9, 1), amount: 1000, currency: "USD", entryable: Transaction.new)
    account.entries.create!(name: "October charge", date: Date.new(2026, 9, 20), amount: 500, currency: "USD", entryable: Transaction.new)
    account.entries.create!(name: "Card payment", date: Date.new(2026, 10, 12), amount: -300, currency: "USD", entryable: Transaction.new)
    materialize_balances(account)

    travel_to Date.new(2026, 10, 30) do
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match "$700.00 of the earlier statement due October 25, 2026 is still unpaid and is charged interest at this APR.", response.body
      assert_no_match "of this statement is still unpaid", response.body
    end

    travel_to Date.new(2026, 10, 20) do
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match "$1,200.00 of this statement is still unpaid. Interest is charged on it at this APR if it is not paid in full by the due date.", response.body
      assert_no_match "of the earlier statement", response.body
    end
  end

  test "credit card overview labels the minimum Plaid reported as the bank's" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment_percent: 2, minimum_payment_floor: 20)
    plaid_account = plaid_items(:one).plaid_accounts.create!(
      name: "Plaid Card", plaid_id: "acc_overview_card", plaid_type: "credit", plaid_subtype: "credit card", currency: "USD", current_balance: 1000
    )
    AccountProvider.create!(account: account, provider: plaid_account)
    account.credit_card.enrich_attribute(:minimum_payment, 120, source: "plaid", ignore_locks: true,
                                         metadata: { "last_statement_issue_date" => "2026-10-10" })

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 2242.12, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='statement-minimum']", text: /\$120\.00/
      assert_select "[data-testid='statement-minimum'] > dt", text: I18n.t("credit_cards.tabs.overview.bank_minimum_label")
    end
  end

  test "credit card overview has no minimum line for a fixed minimum" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment: 25)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 500, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='statement-minimum']", count: 0
      assert_match "above the $25.00 minimum", response.body
    end
  end

  test "credit card overview says the percentage minimum is unknown when the statement is" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment_percent: 2, minimum_payment_floor: 20)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Foreign charge", date: Date.new(2026, 9, 20), amount: 500, currency: "EUR",
        entryable: Transaction.new
      )

      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='statement-minimum']", text: /#{I18n.t("credit_cards.tabs.overview.unknown")}/
    end
  end

  test "credit card overview has no unknown minimum for a 0% rule with no floor" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment_percent: 0, minimum_payment_floor: nil)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Foreign charge", date: Date.new(2026, 9, 20), amount: 500, currency: "EUR",
        entryable: Transaction.new
      )

      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='statement-minimum']", count: 0
    end
  end

  test "credit card overview shows the bank's minimum when the statement is unknown" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment_percent: 2, minimum_payment_floor: 20)
    plaid_account = plaid_items(:one).plaid_accounts.create!(
      name: "Plaid Card", plaid_id: "acc_overview_unknown", plaid_type: "credit", plaid_subtype: "credit card", currency: "USD", current_balance: 1000
    )
    AccountProvider.create!(account: account, provider: plaid_account)
    account.credit_card.enrich_attribute(:minimum_payment, 120, source: "plaid", ignore_locks: true,
                                         metadata: { "last_statement_issue_date" => "2026-10-10" })

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Foreign charge", date: Date.new(2026, 9, 20), amount: 500, currency: "EUR",
        entryable: Transaction.new
      )

      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='statement-minimum']", text: /\$120\.00/
      assert_select "[data-testid='statement-minimum'] > dt", text: I18n.t("credit_cards.tabs.overview.bank_minimum_label")
    end
  end

  test "credit card overview shows no unknown minimum when the bank reports none and the statement is unknown" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment_percent: 2, minimum_payment_floor: 20)
    plaid_account = plaid_items(:one).plaid_accounts.create!(
      name: "Plaid Card", plaid_id: "acc_overview_zero", plaid_type: "credit", plaid_subtype: "credit card", currency: "USD", current_balance: 1000
    )
    AccountProvider.create!(account: account, provider: plaid_account)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Foreign charge", date: Date.new(2026, 9, 20), amount: 500, currency: "EUR",
        entryable: Transaction.new
      )

      get account_url(account, tab: "overview")
      assert_select "[data-testid='statement-minimum']", text: /#{I18n.t("credit_cards.tabs.overview.unknown")}/, count: 1

      account.credit_card.enrich_attribute(:minimum_payment, 0, source: "plaid", ignore_locks: true,
                                           metadata: { "last_statement_issue_date" => "2026-10-10" })
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid='statement-minimum']", count: 0
    end
  end

  test "credit card overview hides the minimum warning when minimum payment is blank" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment: nil)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 100, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_no_match "This statement came to", response.body
    end
  end

  test "credit card overview shows the remaining amount and partial status" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 100, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Card payment", date: Date.new(2026, 10, 12), amount: -40, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      # What is still owed on the statement, 100 less the 40 paid, leads the
      # tab; the bill card shows the statement, the payment and what is left.
      assert_select "[data-testid=credit-card-hero] p.text-2xl", text: Money.new(60, "USD").format
      bill_card = Nokogiri::HTML(response.body)
        .css("[data-testid=credit-card-summary-grid] > section:first-child")
        .first
      rows = bill_card.css("dl > div").to_h { |row| [ row.at_css("dt").text.strip, row.at_css("dd").text.strip ] }
      assert_equal Money.new(100, "USD").format, rows[I18n.t("credit_cards.tabs.overview.statement_balance")]
      assert_equal Money.new(40, "USD").format, rows[I18n.t("credit_cards.tabs.overview.paid_since_close")]
      assert_equal Money.new(60, "USD").format, rows[I18n.t("credit_cards.tabs.overview.still_owed")]
      assert_match I18n.t("credit_cards.tabs.overview.status_partial"), response.body
    end
  end

  # The row sits in a plain <dd> with no focusable ancestor, so the hint needs
  # its own button for keyboard and screen reader users to reach it.
  test "card overview gives the balance corrections hint a focusable trigger" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 16, due_day: 6)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(name: "Closed charge", date: Date.new(2026, 10, 1), amount: 800, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Open charge", date: Date.new(2026, 10, 20), amount: 100, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Balance update", date: Date.new(2026, 10, 25), amount: 5_000, currency: "USD", entryable: Valuation.new(kind: "reconciliation"))
      materialize_balances(account)
      assert_not account.credit_card.statement_summary(as_of: Date.current, viewer: users(:family_admin)).adjustments.zero?

      get account_url(account, tab: "overview")

      assert_response :success
      row = css_select("dl > div").find { |div| div.at_css("dt")&.text&.strip == I18n.t("credit_cards.tabs.overview.balance_updates") }
      assert row, "expected a balance corrections row"
      trigger = row.at_css("dd button[aria-describedby]")
      assert trigger, "expected a focusable tooltip trigger in the balance corrections row"
      assert_equal I18n.t("credit_cards.tabs.overview.balance_updates_tooltip"),
                   row.at_css("##{trigger['aria-describedby']}[role=tooltip]").text.strip
    end
  end

  test "credit card overview shows the cycle breakdown and next close" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 10, 12), amount: 100, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Card payment", date: Date.new(2026, 10, 14), amount: -40, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match I18n.t("credit_cards.tabs.overview.charges"), response.body
      assert_match I18n.t("credit_cards.tabs.overview.payments_applied"), response.body
      assert_match Money.new(100, "USD").format, response.body
      # A payment is shown as a credit, so the rows add up to the total below.
      assert_select "[data-testid=credit-card-summary-grid] dd", text: Money.new(-40, "USD").format
      assert_select "[data-testid=credit-card-summary-grid] dd", text: Money.new(60, "USD").format
      assert_match I18n.t("credit_cards.tabs.overview.closes_on_days", date: I18n.l(Date.new(2026, 11, 10), format: :long), count: 25), response.body
      # 26 Oct is the closed bill's due date, so only the bill card gives it
      due_line = I18n.t("credit_cards.tabs.overview.due_on_days", date: I18n.l(Date.new(2026, 10, 26), format: :long), count: 10)
      assert_equal 1, response.body.scan(due_line).size
    end
  end

  test "credit card overview shows the next open scheduled card payment" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)

    travel_to Date.new(2026, 10, 16) do
      series = account.inbound_recurring_transfers.create!(
        family: account.family,
        account: accounts(:depository),
        name: "Card payment",
        amount: 40,
        currency: "USD",
        expected_day_of_month: 24,
        last_occurrence_date: Date.new(2026, 9, 24),
        next_expected_date: Date.new(2026, 10, 24),
        manual: true
      )
      open_due = series.recurring_occurrences.open_status.minimum(:due_on)

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match I18n.t(
        "credit_cards.tabs.overview.scheduled_payment",
        amount: Money.new(40, "USD").format,
        date: I18n.l(open_due, format: :long)
      ), response.body
    end
  end

  test "credit card overview hides a scheduled payment from a member without its source" do
    sign_in users(:family_member)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)
    account.inbound_recurring_transfers.create!(
      family: account.family,
      account: accounts(:investment),
      name: "Card payment",
      amount: 40,
      currency: "USD",
      expected_day_of_month: 24,
      last_occurrence_date: 2.months.ago.to_date,
      next_expected_date: 1.month.from_now.to_date,
      bill_type: "transfer",
      manual: true
    )

    materialize_balances(account)
    get account_url(account, tab: "overview")

    assert_response :success
    assert_no_match "Scheduled payment", response.body
  end

  test "credit card overview highlights an overdue statement" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 5, due_day: 21)

    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 552, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-hero] p.text-destructive", text: I18n.t("credit_cards.tabs.overview.due_overdue_days", date: I18n.l(Date.new(2026, 10, 21), format: :long), count: 9)
    end
  end

  test "credit card overview does not call an unknown bill overdue" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)
    account.update!(plaid_account: plaid_accounts(:one))

    travel_to Date.new(2026, 10, 27) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 10, 14), amount: 100, currency: "USD",
        entryable: Transaction.new
      )

      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-summary-grid]", text: /#{Regexp.escape(I18n.t("credit_cards.tabs.overview.unknown"))}/
      assert_select "[data-testid=credit-card-summary-grid]",
        text: /#{Regexp.escape(I18n.l(Date.new(2026, 10, 26), format: :long))}/, count: 0
    end
  end

  test "credit card overview shows the payment due this month for an early close day" do
    sign_in users(:family_admin)
    accounts(:credit_card).credit_card.update!(statement_close_day: 10, due_day: 26)

    # A card closing on the 10th and due on the 26th, read on the 16th. The
    # bill due is the statement that closed on the 10th, which falls on the 26th
    # of THIS month -- not the 26th of next, which is the statement still
    # building and not yet owed.
    travel_to Date.new(2026, 10, 16) do
      materialize_balances(accounts(:credit_card))
      get account_url(accounts(:credit_card), tab: "overview")

      assert_response :success
      assert_match I18n.l(Date.new(2026, 10, 26), format: :long), response.body
      assert_match I18n.t("credit_cards.tabs.overview.due_on_days", date: I18n.l(Date.new(2026, 10, 26), format: :long), count: 10), response.body
    end
  end

  test "credit card overview keeps an unpaid statement's deadline on the bill after the next close" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45)

    # Closes on the 10th, due 45 days later: the 10 Sep bill is due 25 Oct,
    # after the 10 Oct close, and is still unpaid on 12 Oct.
    travel_to Date.new(2026, 10, 12) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 1), amount: 100, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Next cycle charge", date: Date.new(2026, 9, 20), amount: 50, currency: "USD",
        entryable: Transaction.new
      )
      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      bill_card = Nokogiri::HTML(response.body)
        .css("[data-testid=credit-card-hero]")
        .first
      assert_includes bill_card.text, I18n.t("credit_cards.tabs.overview.due_on_days", date: I18n.l(Date.new(2026, 10, 25), format: :long), count: 13)
      # The card's amount is the 10 Oct statement's 150; only September's 100 is due on 25 Oct.
      assert_includes bill_card.text, Money.new(150, "USD").format
      assert_includes bill_card.css("[data-testid=earlier-bill-remaining]").text,
        I18n.t("credit_cards.tabs.overview.earlier_bill_remaining", amount: Money.new(100, "USD").format)
      assert_no_match I18n.l(Date.new(2026, 11, 24), format: :long), response.body
    end
  end

  # With a 60-day offset the bill held on 10 Apr is February's, two
  # statements back, so the line cannot call it the previous one.
  test "credit card overview words a bill two statements back as an earlier one" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 60)

    travel_to Date.new(2026, 4, 10) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 2, 1), amount: 100, currency: "USD",
        entryable: Transaction.new
      )
      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=earlier-bill-remaining]", text: "$100.00 from an earlier statement is due by then"
    end
  end

  test "credit card overview highlights an earlier statement unpaid past its deadline" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45)

    # The 10 Sep bill was due 25 Oct; the 10 Oct bill is not due until 24 Nov.
    travel_to Date.new(2026, 10, 26) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 1), amount: 100, currency: "USD",
        entryable: Transaction.new
      )
      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-hero] p.text-destructive",
        text: I18n.t("credit_cards.tabs.overview.due_overdue_days", date: I18n.l(Date.new(2026, 10, 25), format: :long), count: 1)
    end
  end

  test "credit card overview keeps an overdue earlier statement overdue across the following close" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45)
    account.entries.create!(
      name: "Cycle charge", date: Date.new(2026, 9, 1), amount: 100, currency: "USD",
      entryable: Transaction.new
    )
    materialize_balances(account)

    # The 10 Sep bill was due 25 Oct and nothing has been paid; the 10 Nov
    # close does not clear it.
    { Date.new(2026, 11, 9) => 15, Date.new(2026, 11, 10) => 16 }.each do |as_of, days|
      travel_to as_of do
        get account_url(account, tab: "overview")

        assert_response :success
        assert_select "[data-testid=credit-card-hero] p.text-destructive",
          text: I18n.t("credit_cards.tabs.overview.due_overdue_days", date: I18n.l(Date.new(2026, 10, 25), format: :long), count: days)
      end
    end
  end

  test "credit card overview shows an overdue earlier statement as overdue when the latest one is covered" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45)
    [ [ Date.new(2026, 9, 10), 1000 ], [ Date.new(2026, 10, 10), 100 ] ].each do |close, printed|
      statement = AccountStatement.new(
        family: account.family, account: account, period_start_on: close - 28, period_end_on: close,
        closing_balance: printed, currency: "USD", upload_status: "stored"
      )
      statement.original_file.attach(io: StringIO.new("%PDF-1.4 #{SecureRandom.hex(8)}"), filename: "statement.pdf", content_type: "application/pdf")
      statement.save!
    end
    account.entries.create!(
      name: "Payment", date: Date.new(2026, 10, 20), amount: -200, currency: "USD",
      entryable: Transaction.new
    )
    materialize_balances(account)

    # September's 1,000 bill was due 25 Oct and only 200 has been paid; the
    # October bill of 100 being covered does not make it paid, so the 800
    # still owed on September's leads the tab.
    travel_to Date.new(2026, 10, 26) do
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-hero]", count: 1 do
        assert_select "h4", text: I18n.t("credit_cards.tabs.overview.statement_to_pay")
        assert_select "p.text-2xl", text: "$800.00"
        assert_select "p.text-destructive",
          text: I18n.t("credit_cards.tabs.overview.due_overdue_days", date: I18n.l(Date.new(2026, 10, 25), format: :long), count: 1)
        assert_select "[data-testid=earlier-bill-remaining]",
          text: I18n.t("credit_cards.tabs.overview.earlier_bill_remaining", amount: "$800.00")
      end
    end
  end

  # Without a due rule the forecast still leads once the bill is settled; only
  # its due date is left out. A 200 credit at the close and 300 charged since
  # bring a 100 statement, not the 300 charged.
  test "credit card overview leads with the forecast on a card without a due rule" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: nil, apr: nil)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(name: "Overpayment", date: Date.new(2026, 10, 1), amount: -200, currency: "USD", entryable: Transaction.new)
      account.entries.create!(name: "Cycle charge", date: Date.new(2026, 10, 12), amount: 300, currency: "USD", entryable: Transaction.new)
      materialize_balances(account)

      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-hero]", count: 1 do
        assert_select "[data-testid=next-statement]", text: I18n.t("credit_cards.tabs.overview.forecast_amount", amount: "$100.00")
        assert_select "p", text: /\ADue /, count: 0
      end
    end
  end

  test "credit card overview keeps an earlier statement's deadline when its payments cannot be read" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45)
    [ Date.new(2026, 9, 10), Date.new(2026, 10, 10) ].each do |close|
      statement = AccountStatement.new(
        family: account.family, account: account, period_start_on: close - 28, period_end_on: close,
        closing_balance: 1000, currency: "USD", upload_status: "stored"
      )
      statement.original_file.attach(io: StringIO.new("%PDF-1.4 #{SecureRandom.hex(8)}"), filename: "statement.pdf", content_type: "application/pdf")
      statement.save!
    end
    account.entries.create!(
      name: "Foreign credit", date: Date.new(2026, 9, 20), amount: -1, currency: "EUR",
      entryable: Transaction.new
    )

    # The EUR credit cannot be added up, so September's 25 Oct deadline stays
    # in place of October's 24 Nov.
    travel_to Date.new(2026, 10, 26) do
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-hero]",
        text: /#{Regexp.escape(I18n.t("credit_cards.tabs.overview.due_overdue_days", date: I18n.l(Date.new(2026, 10, 25), format: :long), count: 1))}/
      assert_select "[data-testid=credit-card-hero]",
        text: /#{Regexp.escape(I18n.l(Date.new(2026, 11, 24), format: :long))}/, count: 0
    end
  end

  # October's 100 is covered, but what is left of September's 1,000 is unknown
  # beside the EUR credit. The tab must still lead with that bill, as unknown,
  # rather than drop it or read $0.00 against September's passed deadline.
  test "credit card overview shows an earlier statement's unknown amount as unknown" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45)
    store_card_statements(account, Date.new(2026, 9, 10) => 1000, Date.new(2026, 10, 10) => 100)
    account.entries.create!(
      name: "Foreign credit", date: Date.new(2026, 9, 20), amount: -1, currency: "EUR",
      entryable: Transaction.new
    )
    account.entries.create!(
      name: "Payment", date: Date.new(2026, 10, 20), amount: -200, currency: "USD",
      entryable: Transaction.new
    )

    travel_to Date.new(2026, 10, 26) do
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-hero]", count: 1 do
        assert_select "h4", text: I18n.t("credit_cards.tabs.overview.statement_to_pay")
        assert_select "p.text-2xl", text: I18n.t("credit_cards.tabs.overview.unknown")
        assert_select "p",
          text: I18n.t("credit_cards.tabs.overview.due_overdue_days", date: I18n.l(Date.new(2026, 10, 25), format: :long), count: 1)
        assert_select "[data-testid=earlier-bill-unknown]", text: I18n.t("credit_cards.tabs.overview.earlier_bill_unknown")
        assert_select "[data-testid=earlier-bill-remaining]", count: 0
      end
    end
  end

  # The other side: payments that can be read and cover September settle it
  # whatever the EUR credit adds, so October's bill and deadline stand.
  test "credit card overview shows the last statement's amount once readable payments settle the earlier one" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: nil, due_days_after_close: 45)
    store_card_statements(account, Date.new(2026, 9, 10) => 1000, Date.new(2026, 10, 10) => 100)
    account.entries.create!(
      name: "Payment", date: Date.new(2026, 9, 20), amount: -1000, currency: "USD",
      entryable: Transaction.new
    )
    account.entries.create!(
      name: "Foreign credit", date: Date.new(2026, 9, 22), amount: -1, currency: "EUR",
      entryable: Transaction.new
    )

    travel_to Date.new(2026, 10, 26) do
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-hero]", count: 1 do
        assert_select "p.text-2xl", text: Money.new(100, "USD").format
        assert_select "p",
          text: I18n.t("credit_cards.tabs.overview.due_on_days", date: I18n.l(Date.new(2026, 11, 24), format: :long), count: 29)
      end
      assert_select "[data-testid=earlier-bill-unknown]", count: 0
    end
  end

  test "credit card overview keeps a fixed due day's deadline when a statement closes early" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 13, due_day: 12, due_days_after_close: nil)
    [ Date.new(2026, 6, 13), Date.new(2026, 7, 10) ].each do |close|
      statement = AccountStatement.new(
        family: account.family, account: account, period_start_on: close - 28, period_end_on: close,
        closing_balance: 1000, currency: "USD", upload_status: "stored"
      )
      statement.original_file.attach(io: StringIO.new("%PDF-1.4 #{SecureRandom.hex(8)}"), filename: "statement.pdf", content_type: "application/pdf")
      statement.save!
    end

    # July closed early on 10 Jul, before June's 12 Jul due date; the card
    # still shows the last statement's 12 Aug, not June's as overdue.
    travel_to Date.new(2026, 7, 14) do
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=credit-card-hero]",
        text: /#{Regexp.escape(I18n.t("credit_cards.tabs.overview.due_on_days", date: I18n.l(Date.new(2026, 8, 12), format: :long), count: 29))}/
      assert_select "[data-testid=credit-card-hero] .text-destructive", count: 0
      assert_select "[data-testid=earlier-bill-unknown]", count: 0
    end
  end

  test "credit card overview reads a negative since-statement balance as a credit" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 100, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Payment after the close", date: Date.new(2026, 10, 12), amount: -250, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_match I18n.t("credit_cards.tabs.overview.credit_toward_next"), response.body
    end
  end

  test "credit card overview shows a printed statement's gap from the records as its own line" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 1000, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Charge after the close", date: Date.new(2026, 10, 12), amount: 50, currency: "USD",
        entryable: Transaction.new
      )
      statement = AccountStatement.new(
        family: account.family, account: account, period_start_on: Date.new(2026, 9, 11),
        period_end_on: Date.new(2026, 10, 10), closing_balance: 1200, currency: "USD"
      )
      statement.original_file.attach(io: StringIO.new("%PDF-1.4 gap"), filename: "statement.pdf", content_type: "application/pdf")
      statement.save!

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=statement-gap]", count: 1 do
        assert_select "dt", text: I18n.t("credit_cards.tabs.overview.statement_gap")
        assert_select "dd", text: Money.new(200, "USD").format
      end
      assert_no_match I18n.t("credit_cards.tabs.overview.credit_toward_next"), response.body
    end
  end

  test "credit card overview labels a gap the records hold and the statement does not" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 1000, currency: "USD",
        entryable: Transaction.new
      )
      statement = AccountStatement.new(
        family: account.family, account: account, period_start_on: Date.new(2026, 9, 11),
        period_end_on: Date.new(2026, 10, 10), closing_balance: 800, currency: "USD"
      )
      statement.original_file.attach(io: StringIO.new("%PDF-1.4 gap"), filename: "statement.pdf", content_type: "application/pdf")
      statement.save!

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=statement-gap]", count: 1 do
        assert_select "dt", text: I18n.t("credit_cards.tabs.overview.statement_gap_on_records")
        assert_select "dd", text: Money.new(200, "USD").format
      end
      assert_select "[data-testid=statement-gap] dt", text: I18n.t("credit_cards.tabs.overview.statement_gap"), count: 0
    end
  end

  test "credit card overview shows no gap line when the statement matches the records" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)

    travel_to Date.new(2026, 10, 16) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 1000, currency: "USD",
        entryable: Transaction.new
      )
      statement = AccountStatement.new(
        family: account.family, account: account, period_start_on: Date.new(2026, 9, 11),
        period_end_on: Date.new(2026, 10, 10), closing_balance: 1000, currency: "USD"
      )
      statement.original_file.attach(io: StringIO.new("%PDF-1.4 match"), filename: "statement.pdf", content_type: "application/pdf")
      statement.save!

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      assert_select "[data-testid=statement-gap]", count: 0
    end
  end

  test "credit card overview shows the credit label when a credit outlives the due date" do
    sign_in users(:family_admin)
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26)

    # Keep an activity date equal to the upcoming due date, regardless of
    # when fixtures were loaded. It is valid outside the billing summary.
    entries(:transfer_in).update!(date: Date.new(2026, 11, 26))

    # Read after the 26th: the due date has rolled to the statement still
    # building, and the cardholder has paid down more than that statement has
    # accrued. The credit is the fact worth stating; a due date here would
    # promise a payment the credit may cancel.
    travel_to Date.new(2026, 10, 30) do
      account.entries.create!(
        name: "Cycle charge", date: Date.new(2026, 9, 20), amount: 100, currency: "USD",
        entryable: Transaction.new
      )
      account.entries.create!(
        name: "Payment after the close", date: Date.new(2026, 10, 12), amount: -250, currency: "USD",
        entryable: Transaction.new
      )

      materialize_balances(account)
      get account_url(account, tab: "overview")

      assert_response :success
      due_date_label = I18n.l(Date.new(2026, 11, 26), format: :long)
      assert_select "summary p.uppercase span", text: Date.new(2026, 11, 26).strftime(@user.family.date_format)
      assert_select '[data-testid="credit-card-summary-grid"]', count: 1 do |summary|
        assert_match I18n.t("credit_cards.tabs.overview.credit_toward_next"), summary.text
        assert_no_match due_date_label, summary.text
      end
    end
  end

  test "credit card overview asks for a cycle when none is set" do
    sign_in users(:family_admin)

    materialize_balances(accounts(:credit_card))
    get account_url(accounts(:credit_card), tab: "overview")

    assert_response :success
    assert_match I18n.t("credit_cards.tabs.overview.no_cycle_title"), response.body
  end

  test "account activity marks trade amounts as privacy-sensitive" do
    trade_entry = entries(:trade)
    expected_amount = ApplicationController.helpers.format_money(-trade_entry.amount_money)

    get account_url(accounts(:investment))

    assert_response :success
    assert_select "turbo-frame##{dom_id(trade_entry)} p.privacy-sensitive", text: expected_amount, count: 1
  end

  test "account activity keeps excluded entries visible so they can be restored" do
    trade_entry = entries(:trade)
    trade_entry.update!(excluded: true)

    get account_url(accounts(:investment))

    assert_response :success
    assert_select "turbo-frame##{dom_id(trade_entry)}"
  end

  test "renders investment account with gains chart view" do
    get account_url(accounts(:investment), chart_view: "gains")

    assert_response :success
    assert_select "option[value=gains][selected]"
    assert_select "p", text: I18n.t("UI.account.chart.title.total_gains")
  end

  # The chart and the Schedule tab's forecast card read one projection. The
  # chart used to build one and the Schedule partial a second, for the same
  # date, on every render of a loan's page.
  test "a loan account page builds its payoff projection once for the chart and the Schedule tab" do
    loan_account = accounts(:loan)
    projection = loan_account.loan.payoff_projection(as_of: Date.current)
    Loan.any_instance.expects(:payoff_projection).once.returns(projection)

    get account_url(loan_account)

    assert_response :success
    assert_includes response.body, I18n.t("loans.tabs.schedule.forecasted_payoff_date")
  end

  test "remembers selected per_page across account navigation" do
    other_account = accounts(:credit_card)

    get account_url(@account, per_page: 50)
    assert_response :success
    assert_select "select[name='per_page'] option[value='50'][selected]"

    get account_url(other_account)
    assert_response :success
    assert_select "select[name='per_page'] option[value='50'][selected]"
  end

  test "shares remembered per_page with the global transactions page" do
    get transactions_url(per_page: 100)
    assert_response :success

    get account_url(@account)
    assert_response :success
    assert_select "select[name='per_page'] option[value='100'][selected]"
  end

  test "shares account per_page preference with the global transactions page" do
    get account_url(@account, per_page: 50)
    assert_response :success

    get transactions_url
    assert_response :redirect
    follow_redirect!
    assert_response :success
    assert_select "select[name='per_page'] option[value='50'][selected]"
  end

  test "falls back to default per_page when nothing was stored yet" do
    get account_url(@account)
    assert_response :success
    assert_select "select[name='per_page'] option[value='10'][selected]"
  end

  test "activity pagination keeps activity tab when loaded from holdings tab" do
    investment = accounts(:investment)

    11.times do |i|
      Entry.create!(
        account: investment,
        name: "Test investment activity #{i}",
        date: Date.current - i.days,
        amount: 10 + i,
        currency: investment.currency,
        entryable: Transaction.new
      )
    end

    get account_url(investment, tab: "holdings")

    assert_response :success
    assert_select "a[href*='page=2'][href*='tab=activity']"
    assert_select "a[href*='page=2'][href*='tab=holdings']", count: 0
  end

  test "account activity constrains long category labels before the amount on wide screens" do
    category = categories(:food_and_drink)
    category.update!(name: "Super Long Category Name That Should Stop Before The Amount On Wide Screens Too")

    entry = @account.entries.create!(
      name: "Wide category verification",
      date: Date.current,
      amount: 187.65,
      currency: @account.currency,
      entryable: Transaction.new(category: category)
    )

    get account_url(@account, tab: "activity")

    assert_response :success
    assert_select "##{dom_id(entry.entryable, "category_menu_desktop")}"
    assert_select "##{dom_id(entry.entryable, "category_menu_desktop")}.min-w-0"
    assert_select "##{dom_id(entry.entryable, "category_menu_desktop")}.overflow-hidden"
    assert_select "##{dom_id(entry.entryable, "category_menu_desktop")} button.block"
    assert_select "##{dom_id(entry.entryable, "category_menu_desktop")} button.w-full"
    assert_select "##{dom_id(entry.entryable, "category_menu_desktop")} button.overflow-hidden"
    assert_select "##{dom_id(entry.entryable, "category_menu_desktop")} [data-testid='category-name']"
    assert_select "div.hidden.md\\:flex.min-w-0"
  end

  test "should sync account" do
    post sync_account_url(@account)
    assert_redirected_to account_url(@account)
  end

  test "should get sparkline" do
    get sparkline_account_url(@account)
    assert_response :success
  end

  test "sparkline stays fresh when another account syncs" do
    get sparkline_account_url(@account)
    etag = response.headers["ETag"]

    @account.family.touch(:latest_sync_completed_at)
    get sparkline_account_url(@account), headers: { "If-None-Match" => etag }

    assert_response :not_modified
  end

  test "sparkline is re-rendered when the account's balances change" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    get sparkline_account_url(@account)
    etag = response.headers["ETag"]
    before = response.body

    travel 1.minute do
      @account.balances.create!(date: 3.days.ago.to_date, balance: 1234, start_cash_balance: 1234, currency: @account.currency)
      get sparkline_account_url(@account), headers: { "If-None-Match" => etag }
    end

    assert_response :success
    assert_not_equal before, response.body
  end

  test "sparkline is re-rendered after the account's own sync completes" do
    get sparkline_account_url(@account)
    etag = response.headers["ETag"]

    travel 1.minute do
      @account.syncs.create!(status: "completed", completed_at: Time.current)
      get sparkline_account_url(@account), headers: { "If-None-Match" => etag }
    end

    assert_response :success
  end

  # AccountProvider rows don't touch the account, and swapping one keeps it linked.
  test "sparkline is re-rendered when the account's provider link changes" do
    AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    get sparkline_account_url(@account)
    etag = response.headers["ETag"]

    travel 1.minute do
      @account.account_providers.destroy_all
      other = PlaidAccount.create!(
        plaid_item: plaid_items(:one), plaid_id: "acc_mock_swap", name: "Swapped", plaid_type: "depository",
        currency: "USD", current_balance: 1
      )
      AccountProvider.create!(account: @account, provider: other)
      get sparkline_account_url(@account), headers: { "If-None-Match" => etag }
    end

    assert_response :success
  end

  test "an investment sparkline is re-rendered after any family sync" do
    investment = accounts(:investment)
    get sparkline_account_url(investment)
    etag = response.headers["ETag"]

    travel 1.minute do
      investment.family.touch(:latest_sync_completed_at)
      get sparkline_account_url(investment), headers: { "If-None-Match" => etag }
    end

    assert_response :success
  end

  test "sidebar sparkline URLs carry a version the browser may reuse" do
    get account_url(@account)

    [ sidebar_sparkline_src(dom_id(@account, :sparkline)), sidebar_sparkline_src("depository_sparkline") ].each do |src|
      assert_match(/[?&]v=\h{16}\z/, src)
      get src
      assert_response :success
      assert_includes response.headers["Cache-Control"], "max-age=86400"
    end
  end

  test "a sparkline URL with an outdated version must be revalidated" do
    get sparkline_account_url(@account, v: "outdated")
    assert_response :success
    assert_includes response.headers["Cache-Control"], "max-age=0"

    get accountable_sparkline_url("depository", v: "outdated")
    assert_response :success
    assert_includes response.headers["Cache-Control"], "max-age=0"
  end

  test "a sidebar sparkline URL changes when the account's balances do" do
    get account_url(@account)
    before = sidebar_sparkline_src(dom_id(@account, :sparkline))

    travel 1.minute do
      @account.balances.create!(date: 40.days.ago.to_date, balance: 1, currency: @account.currency)
      get account_url(@account)
    end

    assert_not_equal before, sidebar_sparkline_src(dom_id(@account, :sparkline))
  end

  test "sidebar sparkline URLs change the next day" do
    get account_url(@account)
    before = [ sidebar_sparkline_src(dom_id(@account, :sparkline)), sidebar_sparkline_src("depository_sparkline") ]

    travel 1.day do
      get account_url(@account)
      after = [ sidebar_sparkline_src(dom_id(@account, :sparkline)), sidebar_sparkline_src("depository_sparkline") ]

      assert_not_equal before[0], after[0]
      assert_not_equal before[1], after[1]
    end
  end

  test "sparkline renders an empty series without a trend" do
    empty_series = Series.new(
      start_date: 1.day.ago.to_date,
      end_date: Date.current,
      interval: "1 day",
      values: []
    )
    Account.any_instance.expects(:sparkline_series).returns(empty_series)

    get sparkline_account_url(@account)

    assert_response :success
    assert_select "p.font-mono", count: 0
  end

  test "sparkline does not trigger auto-sync" do
    @user.family.update!(auto_sync_on_login: true)
    Sync.destroy_all
    Family.any_instance.expects(:sync_later).never

    get sparkline_account_url(@account)

    assert_response :success
  end

  test "destroys account" do
    delete account_url(@account)
    assert_redirected_to accounts_path
    assert_enqueued_with job: DestroyJob
    assert_equal "Depository account scheduled for deletion", flash[:notice]
  end

  test "destroy reports failure and keeps the account listed when the enqueue raises" do
    DestroyJob.queue_adapter.stubs(:enqueue).raises(RedisClient::CannotConnectError, "Connection refused")

    delete account_url(@account)

    assert_redirected_to accounts_path
    assert_equal I18n.t("accounts.destroy.failed"), flash[:alert]
    assert_equal "active", @account.reload.status

    get accounts_url
    assert_select "turbo-frame##{dom_id(@account)}"
  end

  test "destroy reports failure when the enqueue is rejected" do
    DestroyJob.queue_adapter.stubs(:enqueue).raises(ActiveJob::EnqueueError, "rejected")

    delete account_url(@account)

    assert_redirected_to accounts_path
    assert_equal I18n.t("accounts.destroy.failed"), flash[:alert]
    assert_nil flash[:notice]
    assert_equal "active", @account.reload.status
  end

  # The second request of a double submit finds the account already pending
  # deletion. It reports failure rather than erroring, enqueues nothing more,
  # and leaves the first request's mark in place.
  test "a second destroy of an account pending deletion reports failure" do
    delete account_url(@account)
    assert_equal "pending_deletion", @account.reload.status

    assert_no_enqueued_jobs(only: DestroyJob) do
      delete account_url(@account)
    end

    assert_redirected_to accounts_path
    assert_equal I18n.t("accounts.destroy.failed"), flash[:alert]
    assert_equal "pending_deletion", @account.reload.status
  end

  test "syncing linked account triggers sync for all provider items" do
    plaid_account = plaid_accounts(:one)
    AccountProvider.create!(account: @account, provider: plaid_account)

    # Reload to ensure the account has the provider association loaded
    @account.reload

    # Mock at the class level since controller loads account from DB
    Account.any_instance.expects(:syncing?).returns(false)
    PlaidItem.any_instance.expects(:syncing?).returns(false)
    PlaidItem.any_instance.expects(:sync_later_with_provider_refresh).once

    post sync_account_url(@account)
    assert_redirected_to account_url(@account)
  end

  test "syncing unlinked account calls account sync_later" do
    Account.any_instance.expects(:syncing?).returns(false)
    Account.any_instance.expects(:sync_later).once

    post sync_account_url(@account)
    assert_redirected_to account_url(@account)
  end

  test "confirms unlink for linked account" do
    plaid_account = plaid_accounts(:one)
    AccountProvider.create!(account: @account, provider: plaid_account)

    get confirm_unlink_account_url(@account)
    assert_response :success
  end

  test "redirects when confirming unlink for unlinked account" do
    get confirm_unlink_account_url(@account)
    assert_redirected_to account_url(@account)
    assert_equal "Account is not linked to a provider", flash[:alert]
  end

  test "unlinks linked account successfully with new system" do
    plaid_account = plaid_accounts(:one)
    AccountProvider.create!(account: @account, provider: plaid_account)
    @account.reload

    assert @account.linked?

    delete unlink_account_url(@account)
    @account.reload

    assert_not @account.linked?
    assert_redirected_to accounts_path
    assert_equal "Account unlinked successfully. It is now a manual account.", flash[:notice]
  end

  test "unlinks linked account successfully with legacy system" do
    plaid_account = plaid_accounts(:one)
    @account.update!(plaid_account_id: plaid_account.id)
    @account.reload

    assert @account.linked?

    delete unlink_account_url(@account)
    @account.reload

    assert_not @account.linked?
    assert_nil @account.plaid_account_id
    assert_redirected_to accounts_path
    assert_equal "Account unlinked successfully. It is now a manual account.", flash[:notice]
  end

  test "redirects when unlinking unlinked account" do
    delete unlink_account_url(@account)
    assert_redirected_to account_url(@account)
    assert_equal "Account is not linked to a provider", flash[:alert]
  end

  test "unlinked account can be deleted" do
    plaid_account = plaid_accounts(:one)
    AccountProvider.create!(account: @account, provider: plaid_account)
    @account.reload

    # Cannot delete while linked
    delete account_url(@account)
    assert_redirected_to account_url(@account)
    assert_equal "Cannot delete a linked account. Please unlink it first.", flash[:alert]

    # Unlink the account
    delete unlink_account_url(@account)
    @account.reload

    # Now can delete
    delete account_url(@account)
    assert_redirected_to accounts_path
    assert_enqueued_with job: DestroyJob
    assert_equal "Depository account scheduled for deletion", flash[:notice]
  end

  test "disabling an account keeps it visible on index" do
    @account.disable!

    get accounts_path

    assert_response :success
    assert_includes @response.body, @account.name
  end

  test "toggle_active disables and re-enables an account" do
    patch toggle_active_account_url(@account)
    assert_redirected_to accounts_path
    @account.reload
    assert @account.disabled?

    patch toggle_active_account_url(@account)
    assert_redirected_to accounts_path
    @account.reload
    assert @account.active?
  end

  test "toggle_exclude_from_reports toggles the flag on an account" do
    assert_not @account.exclude_from_reports?

    patch toggle_exclude_from_reports_account_url(@account)
    assert_redirected_to accounts_path
    @account.reload
    assert @account.exclude_from_reports?

    patch toggle_exclude_from_reports_account_url(@account)
    assert_redirected_to accounts_path
    @account.reload
    assert_not @account.exclude_from_reports?
  end

  test "toggle_exclude_from_reports requires write permission" do
    sign_in users(:family_member)

    patch toggle_exclude_from_reports_account_url(accounts(:credit_card))
    assert_redirected_to account_url(accounts(:credit_card))
  end

  test "logo_options shows the icons found and Brandfetch inside the logo frame without saving" do
    Setting.stubs(:brand_fetch_client_id).returns("test-client-id")
    @account.update!(institution_domain: "krungsri.com")
    @account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "krungsri.com.png",
                         metadata: { "logo_source" => "yandex", "logo_key" => "yandex", "logo_auto" => true })
    icons = [ logo_icon("appstore:123", "appstore", 512, name: "krungsri"),
              logo_icon("yandex", "yandex", 120, body: file_fixture("square-placeholder.png").binread) ]
    Account::LogoFetcher.any_instance.stubs(:candidates).returns(icons)

    get logo_options_account_url(@account), headers: { "Turbo-Frame" => dom_id(@account, :logo_field) }

    assert_response :success
    assert_select "turbo-frame##{dom_id(@account, :logo_field)}"
    assert_select "button[type=button][data-account-logo-picker-choice-param='appstore:123'][title=krungsri]"
    assert_select "button[type=button][data-account-logo-picker-choice-param=brandfetch]"
    assert_select "button[type=button][data-account-logo-picker-choice-param]", 2, "the current icon only resets the choice"
    assert_select "button[type=submit]:not([form])", 0, "choosing an icon saves nothing"
    assert_select "img[src^='data:image/png;base64,']", 2
  end

  test "logo_options searches the domain typed in the form without saving it" do
    @account.update!(institution_domain: "tbank.ru")
    Account::LogoFetcher.expects(:new).with { |account| account.institution_domain == "krungsri.com" && account.institution_name == "Krungsri" }
      .returns(stub(candidates: []))

    get logo_options_account_url(@account), params: { institution_domain: "https://www.krungsri.com/", institution_name: "Krungsri" },
                                            headers: { "Turbo-Frame" => dom_id(@account, :logo_field) }

    assert_response :success
    assert_equal "tbank.ru", @account.reload.institution_domain
  end

  test "logo_options for a new account searches the typed domain" do
    Account::LogoFetcher.expects(:new).with { |account| account.new_record? && account.institution_domain == "krungsri.com" }
      .returns(stub(candidates: []))

    get logo_options_accounts_url, params: { institution_domain: "krungsri.com", institution_name: "Krungsri" },
                                   headers: { "Turbo-Frame" => "logo_field_account" }

    assert_response :success
    assert_select "turbo-frame#logo_field_account"
  end

  test "logo_options keeps an icon selectable when its source now serves a different image" do
    @account.update!(institution_domain: "krungsri.com")
    @account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "krungsri.com.png",
                         metadata: { "logo_source" => "yandex", "logo_key" => "yandex", "logo_auto" => true })
    Account::LogoFetcher.any_instance.stubs(:candidates).returns([ logo_icon("yandex", "yandex", 120) ])

    get logo_options_account_url(@account), headers: { "Turbo-Frame" => dom_id(@account, :logo_field) }

    assert_select "button[data-account-logo-picker-choice-param=yandex]"
  end

  test "logo_options outside the frame goes to the account" do
    get logo_options_account_url(@account)

    assert_redirected_to account_url(@account)
  end

  test "logo_options requires write permission" do
    sign_in users(:family_member)

    get logo_options_account_url(accounts(:credit_card))
    assert_redirected_to account_url(accounts(:credit_card))
  end

  test "select_provider shows available providers" do
    get select_provider_account_url(@account)
    assert_response :success
  end

  test "set_default sets user default account" do
    patch set_default_account_url(@account)
    assert_redirected_to accounts_path
    @user.reload
    assert_equal @account.id, @user.default_account_id
  end

  test "set_default rejects ineligible account type" do
    investment = accounts(:investment)

    patch set_default_account_url(investment)
    assert_redirected_to accounts_path
    assert_equal I18n.t("accounts.set_default.depository_only"), flash[:alert]

    @user.reload
    assert_not_equal investment.id, @user.default_account_id
  end

  test "remove_default clears user default account" do
    @user.update!(default_account: @account)

    patch remove_default_account_url(@account)
    assert_redirected_to accounts_path

    @user.reload
    assert_nil @user.default_account_id
  end

  test "select_provider redirects for already linked account" do
    plaid_account = plaid_accounts(:one)
    AccountProvider.create!(account: @account, provider: plaid_account)

    get select_provider_account_url(@account)
    assert_redirected_to account_url(@account)
    assert_equal "Account is already linked to a provider", flash[:alert]
  end

  test "unlink preserves SnaptradeAccount record" do
    snaptrade_account = snaptrade_accounts(:fidelity_401k)
    investment = accounts(:investment)
    AccountProvider.create!(account: investment, provider: snaptrade_account)
    investment.reload

    assert investment.linked?

    delete unlink_account_url(investment)
    investment.reload

    assert_not investment.linked?
    assert_redirected_to accounts_path
    # SnaptradeAccount should still exist (not destroyed)
    assert SnaptradeAccount.exists?(snaptrade_account.id), "SnaptradeAccount should be preserved after unlink"
    # But AccountProvider should be gone
    assert_not AccountProvider.exists?(provider_type: "SnaptradeAccount", provider_id: snaptrade_account.id)
  end

  test "unlink does not enqueue SnapTrade cleanup job" do
    snaptrade_account = snaptrade_accounts(:fidelity_401k)
    investment = accounts(:investment)
    AccountProvider.create!(account: investment, provider: snaptrade_account)
    investment.reload

    assert_no_enqueued_jobs(only: SnaptradeConnectionCleanupJob) do
      delete unlink_account_url(investment)
    end
  end

  test "unlink detaches holdings from SnapTrade provider" do
    snaptrade_account = snaptrade_accounts(:fidelity_401k)
    investment = accounts(:investment)
    ap = AccountProvider.create!(account: investment, provider: snaptrade_account)

    # Assign a holding to this provider
    holding = holdings(:one)
    holding.update!(account_provider: ap)

    delete unlink_account_url(investment)
    holding.reload

    assert_nil holding.account_provider_id, "Holding should be detached from provider after unlink"
  end

  # Regression for #2516: the account sidebar fragment cache renders DS::* view
  # components, which Rails' ERB dependency tracker mis-parses as a bogus "Ds/D"
  # template dependency. With automatic digesting enabled that logged
  # "Couldn't find template for digesting: Ds/D" on every cache miss. The
  # fragment is manually versioned and opts out of digesting via skip_digest.
  test "sidebar fragment cache does not log a bogus template digest error" do
    log = StringIO.new
    logger = ActiveSupport::Logger.new(log)

    original_perform_caching = ActionController::Base.perform_caching
    original_view_logger = ActionView::Base.logger
    original_rails_logger = Rails.logger

    ActionController::Base.perform_caching = true
    ActionView::Base.logger = logger
    Rails.logger = logger

    get accounts_path
    assert_response :success
    assert_no_match(/Couldn't find template for digesting/, log.string)
  ensure
    ActionController::Base.perform_caching = original_perform_caching
    ActionView::Base.logger = original_view_logger
    Rails.logger = original_rails_logger
  end

  # --- member-owned connections (issue #3579) ------------------------------

  test "an owner is not shown a connection carrying an account they cannot see" do
    # Ownership must not widen exposure: the card renders the item's accounts
    # unfiltered (and is re-rendered by a viewer-less broadcast), so the whole
    # card is withheld rather than shown with a filtered list.
    member = users(:family_member)
    family = families(:dylan_family)
    item = PlaidItem.create!(
      family: family, plaid_id: "item_card_#{SecureRandom.hex(4)}",
      access_token: "token", name: "Owned Bank", owner: member
    )
    hidden = Account.create!(
      family: family, owner: users(:family_admin), name: "Not Shared With Member",
      balance: 100, currency: "USD", accountable: Depository.new
    )
    hidden.account_shares.destroy_all
    plaid_account = PlaidAccount.create!(
      plaid_item: item, name: "Hidden Feed", plaid_id: "acct_card_#{SecureRandom.hex(4)}",
      plaid_type: "depository", plaid_subtype: "checking", currency: "USD",
      current_balance: 100, available_balance: 100
    )
    AccountProvider.create!(account: hidden, provider: plaid_account)

    sign_in member
    get accounts_url

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(item)}", count: 0
    assert_no_match(/Not Shared With Member/, response.body)
  end

  test "an owner is shown their freshly connected item before it has any accounts" do
    # The case ownership visibility exists for: just connected, nothing synced.
    member = users(:family_member)
    item = PlaidItem.create!(
      family: families(:dylan_family), plaid_id: "item_fresh_#{SecureRandom.hex(4)}",
      access_token: "token", name: "Fresh Bank", owner: member
    )

    sign_in member
    get accounts_url

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(item)}", count: 1
  end


  test "an owner sees the management controls on their own connection card" do
    member = users(:family_member)
    item = PlaidItem.create!(
      family: families(:dylan_family), plaid_id: "item_ctrl_#{SecureRandom.hex(4)}",
      access_token: "token", name: "Controls Bank", owner: member
    )

    sign_in member
    get accounts_url

    assert_response :success
    assert_select "a[href=?]", edit_plaid_item_path(item, add_accounts: true), count: 1
  end

  test "a member demoted to guest loses the controls on a connection they own" do
    member = users(:family_member)
    item = PlaidItem.create!(
      family: families(:dylan_family), plaid_id: "item_demote_#{SecureRandom.hex(4)}",
      access_token: "token", name: "Demoted Bank", owner: member
    )
    member.update!(role: :guest)

    sign_in member
    get accounts_url

    assert_response :success
    assert_select "a[href=?]", edit_plaid_item_path(item, add_accounts: true), count: 0
  end

  test "a member sees no controls on a connection someone else owns" do
    item = PlaidItem.create!(
      family: families(:dylan_family), plaid_id: "item_noctrl_#{SecureRandom.hex(4)}",
      access_token: "token", name: "Admin Bank", owner: users(:family_admin)
    )

    sign_in users(:family_member)
    get accounts_url

    assert_response :success
    assert_select "a[href=?]", edit_plaid_item_path(item, add_accounts: true), count: 0
  end

  test "reorder saves the manual order of one account group" do
    # Same shape as the sidebar's sortable-list: group in the URL, ids in the body.
    patch reorder_accounts_url(group: "depository"), params: { account_ids: [ accounts(:connected).id, @account.id ] }, as: :json

    assert_response :success
    assert_equal [ accounts(:connected).id, @account.id ], @user.reload.manual_account_order["depository"]
  end

  test "reorder drops accounts from another family" do
    foreign = families(:empty).accounts.create!(name: "Foreign", currency: "USD", balance: 0, accountable: Depository.new, owner: users(:empty))

    patch reorder_accounts_url, params: { group: "depository", account_ids: [ foreign.id, @account.id ] }, as: :json

    assert_response :success
    assert_equal [ @account.id ], @user.reload.manual_account_order["depository"]
  end

  test "reorder rejects an unknown group" do
    patch reorder_accounts_url, params: { group: "not_a_type", account_ids: [ @account.id ] }, as: :json

    assert_response :unprocessable_entity
    assert_nil @user.reload.manual_account_order["not_a_type"]
  end

  test "sidebar shows drag handles only with the manual account order" do
    get account_url(@account)
    assert_select "[data-controller~='sortable-list']", count: 0

    @user.update!(default_account_order: "manual")
    get account_url(@account)
    assert_select "[data-controller~='sortable-list'][data-sortable-list-url-value=?]", reorder_accounts_path(group: "depository")
    assert_select "[data-sortable-list-target='item'][data-sortable-list-id=?]", @account.id
  end

  private
    # A manual (unsynced) account with no entries, so counts stay exact.
    def create_manual_account
      @user.family.accounts.create!(
        name: "Manual test account",
        balance: 100,
        currency: "USD",
        accountable: Depository.new
      )
    end

    def sidebar_sparkline_src(frame_id)
      css_select("turbo-frame##{frame_id}").first["src"]
    end

    def logo_icon(key, source, size, name: nil, body: "\x89PNG".b)
      Account::LogoFetcher::Icon.new(key:, source:, name:, body:, size:, content_type: "image/png", extension: "png")
    end

    # Stored statements printing the given closing balance on each close date.
    def store_card_statements(account, closing_balances)
      closing_balances.each do |close, printed|
        statement = AccountStatement.new(
          family: account.family, account: account, period_start_on: close - 28, period_end_on: close,
          closing_balance: printed, currency: "USD", upload_status: "stored"
        )
        statement.original_file.attach(io: StringIO.new("%PDF-1.4 #{SecureRandom.hex(8)}"), filename: "statement.pdf", content_type: "application/pdf")
        statement.save!
      end
    end

    # The Overview reads the account's balance records, which sync builds from
    # the entries. Tests build them after creating entries directly.
    # Every amount on the card Overview sits inside something privacy mode masks.
    def assert_unmasked_amounts_absent
      overview = css_select("[data-testid='credit-card-hero']").first.parent.parent
      shown = overview.xpath(".//text()[contains(., '$')][not(ancestor::*[contains(concat(' ', normalize-space(@class), ' '), ' privacy-sensitive ')])]")
      assert_empty shown.map { |node| node.text.strip }, "amounts privacy mode leaves readable"
    end

    def upload_card_statement(account, period_end_on:, closing_balance:)
      statement = AccountStatement.new(
        family: account.family, account: account, period_start_on: period_end_on - 28, period_end_on: period_end_on,
        closing_balance: closing_balance, currency: account.currency, upload_status: "stored"
      )
      statement.original_file.attach(io: StringIO.new("%PDF-1.4 #{SecureRandom.hex(8)}"), filename: "statement.pdf", content_type: "application/pdf")
      statement.save!
      statement
    end

    def materialize_balances(account)
      Balance::Materializer.new(account, strategy: :forward).materialize_balances
    end

    # Lucide SVGs carry no icon-name class, so an icon is identified by its path data.
    def eye_off_icon_paths
      Nokogiri::HTML::DocumentFragment.parse(ApplicationController.helpers.icon("eye-off")).css("path").map { |path| path["d"] }
    end

    # #3630. Links a shared and an unshared account to +item+ through two fresh
    # provider rows built by the block, and returns them in that order. Shares
    # are reset first so the member's access is exactly the one granted here.
    def link_two_accounts_to(item)
      admin = users(:family_admin)
      member = users(:family_member)
      shared = accounts(:depository)
      unshared = accounts(:investment)
      unshared.update!(name: "Unshared Brokerage 235")

      [ shared, unshared ].each_with_index do |account, index|
        account.update!(owner: admin)
        account.account_shares.destroy_all
        AccountProvider.create!(account: account, provider: yield(item, index))
      end
      shared.account_shares.create!(user: member, permission: "read_only")

      [ shared, unshared ]
    end
end

class AccountsControllerSimplefinCtaTest < ActionDispatch::IntegrationTest
  fixtures :users, :families

  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
  end

  test "when unlinked SFAs exist and manuals exist, shows setup button only" do
    item = SimplefinItem.create!(family: @family, name: "Conn", access_url: "https://example.com/access")
    # Unlinked SFA (no account and no provider link)
    item.simplefin_accounts.create!(name: "A", account_id: "sf_a", currency: "USD", current_balance: 1, account_type: "depository")
    # One manual account available
    Account.create!(family: @family, name: "Manual A", currency: "USD", balance: 0, accountable_type: "Depository", accountable: Depository.create!(subtype: "checking"))

    get accounts_path
    assert_response :success
    # Expect setup link present
    assert_includes @response.body, setup_accounts_simplefin_item_path(item)
    # Relink modal (SimpleFin-specific) should not be present anymore
    refute_includes @response.body, "Link existing accounts"
  end

  test "when SFAs exist and none unlinked and manuals exist, no relink modal is shown (unified flow)" do
    item = SimplefinItem.create!(family: @family, name: "Conn2", access_url: "https://example.com/access")
    # Create a manual linked to SFA so unlinked count == 0
    sfa = item.simplefin_accounts.create!(name: "B", account_id: "sf_b", currency: "USD", current_balance: 1, account_type: "depository")
    linked = Account.create!(family: @family, name: "Linked", currency: "USD", balance: 0, accountable_type: "Depository", accountable: Depository.create!(subtype: "savings"))
    # Legacy association sufficient to count as linked
    sfa.update!(account: linked)

    # Also create another manual account to make manuals_exist true
    Account.create!(family: @family, name: "Manual B", currency: "USD", balance: 0, accountable_type: "Depository", accountable: Depository.create!(subtype: "checking"))

    get accounts_path
    assert_response :success
    # The SimpleFin-specific relink modal is removed in favor of unified provider flow
    refute_includes @response.body, "Link existing accounts"
  end

  test "when no SFAs exist, shows neither CTA" do
    item = SimplefinItem.create!(family: @family, name: "Conn3", access_url: "https://example.com/access")

    get accounts_path
    assert_response :success
    refute_includes @response.body, setup_accounts_simplefin_item_path(item)
    refute_includes @response.body, "Link existing accounts"
  end
end
