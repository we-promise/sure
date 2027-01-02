require "test_helper"

class SimplefinItemsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  fixtures :users, :families
  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
    @simplefin_item = SimplefinItem.create!(
      family: @family,
      name: "Test Connection",
      access_url: "https://example.com/test_access"
    )
    # Setup tokens are checked before the claim job runs; keep tests off DNS.
    Provider::Simplefin.any_instance.stubs(:resolve_addresses).returns([ "93.184.216.34" ])
  end

  include ProviderLinkAuthorizationTests
  # The shared dialog test links through AccountProvider only, which SimpleFIN's
  # select already hides, so the legacy-FK dialog case is tested below.
  provider_link_authorization_tests(
    select_url: :select_existing_account_simplefin_items_url,
    link_url: :link_existing_account_simplefin_items_url,
    target: ->(owner) {
      @family.accounts.create!(owner: owner, name: "Manual Checking", balance: 0, currency: "USD",
                               accountable: Depository.create!(subtype: "checking"))
    },
    provider_account: -> {
      @simplefin_item.simplefin_accounts.create!(name: "SF Checking", account_id: SecureRandom.hex(6),
                                                 account_type: "depository", currency: "USD", current_balance: 0)
    },
    provider_param: :simplefin_account_id,
    relinks: true,
    dialog_names_linked: false,
    unshared_as_missing: true
  )

  test "select_existing_account outside a turbo frame is refused with a redirect back" do
    account = provider_link_member_account("read_write")

    get select_existing_account_simplefin_items_url, params: { account_id: account.id },
        headers: { "Referer" => account_url(account) }

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "link_existing_account refuses to clear a legacy link held by an account the admin cannot write" do
    holder = provider_link_member_account("read_write")
    sfa = provider_link_new_provider_account
    holder.update!(simplefin_account_id: sfa.id)
    target_account = provider_link_admin_account

    assert_no_enqueued_jobs(only: DestroyJob) do
      assert_no_difference "AccountProvider.count" do
        post link_existing_account_simplefin_items_url, params: { account_id: target_account.id, simplefin_account_id: sfa.id }
      end
    end

    assert_provider_link_refused
    assert_equal sfa.id, holder.reload.simplefin_account_id
    assert_nil sfa.reload.account_provider
    refute holder.pending_deletion?
  end

  test "select_existing_account does not offer legacy links held by an account the admin cannot write" do
    hidden = provider_link_member_account(nil, name: "Hidden legacy holder #{SecureRandom.hex(4)}")
    hidden_sfa = provider_link_new_provider_account
    hidden.update!(simplefin_account_id: hidden_sfa.id)
    visible = provider_link_admin_account(name: "Visible legacy holder #{SecureRandom.hex(4)}")
    visible_sfa = provider_link_new_provider_account
    visible.update!(simplefin_account_id: visible_sfa.id)
    target_account = provider_link_admin_account

    get select_existing_account_simplefin_items_url, params: { account_id: target_account.id }

    assert_response :success
    refute_includes response.body, hidden.name
    assert_select %(input[value="#{hidden_sfa.id}"]), count: 0
    assert_includes response.body, visible.name
    assert_select %(input[value="#{visible_sfa.id}"]), count: 1
  end


  test "should destroy simplefin item" do
    assert_difference("SimplefinItem.count", 0) do # doesn't actually delete immediately
      delete simplefin_item_url(@simplefin_item)
    end

    assert_redirected_to accounts_path
    @simplefin_item.reload
    assert @simplefin_item.scheduled_for_deletion?
  end

  test "should sync simplefin item" do
    post sync_simplefin_item_url(@simplefin_item)
    assert_redirected_to accounts_path
  end

  test "balances enqueues SyncJob and returns sync id as JSON" do
    # Expect a Sync to be enqueued via SyncJob
    SyncJob.expects(:perform_later).with do |sync, opts|
      sync.is_a?(Sync) && opts.is_a?(Hash) && opts[:balances_only] == true
    end.once

    post balances_simplefin_item_url(@simplefin_item, format: :json)

    assert_response :success
    body = JSON.parse(@response.body)
    assert_equal true, body["ok"], "expected ok: true"
    assert body["sync_id"].present?, "expected sync_id to be present"
    assert_equal true, Sync.find(body["sync_id"]).data["balances_only"], "full sync requests must not join it"
  end

  test "relink does not disable a previously linked account that still has other provider links" do
    # Create two manual accounts A and B
    account_a = Account.create!(
      family: @family,
      name: "Manual A",
      balance: 0,
      currency: "USD",
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "checking")
    )

    account_b = Account.create!(
      family: @family,
      name: "Manual B",
      balance: 0,
      currency: "USD",
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "savings")
    )

    # Create a SimpleFIN account under the same item
    sfa_primary = SimplefinAccount.create!(
      simplefin_item: @simplefin_item,
      name: "SF A",
      account_id: "sf_a",
      account_type: "depository",
      currency: "USD",
      current_balance: 0
    )

    # Link the primary SimpleFIN provider to account A via AccountProvider (legacy link cleared by action)
    AccountProvider.create!(account: account_a, provider: sfa_primary)

    # Also link a different provider TYPE (Plaid) to account A so it is NOT orphaned
    plaid_item = PlaidItem.create!(family: @family, name: "Plaid Conn", access_token: "test-token", plaid_id: "test-plaid-id")
    plaid_acct = PlaidAccount.create!(
      plaid_item: plaid_item,
      plaid_id: "test-plaid-acct",
      name: "Plaid A",
      plaid_type: "depository",
      currency: "USD",
      current_balance: 0
    )
    AccountProvider.create!(account: account_a, provider: plaid_acct)

    # Perform relink: point sfa_primary at account B
    post link_existing_account_simplefin_items_path, params: {
      account_id: account_b.id,
      simplefin_account_id: sfa_primary.id
    }

    assert_response :see_other

    # Reload and assert: account A should not be hidden because it has another provider link
    account_a.reload
    assert account_a.account_providers.any?, "expected previous account to still have provider links"
    refute_equal "pending_deletion", account_a.status, "previous account should not be hidden when still linked to other providers"

    # And the AccountProvider for sfa_primary should now point to account B
    ap = AccountProvider.find_by(provider: sfa_primary)
    assert_equal account_b.id, ap.account_id
  end

  test "relink hides a previously linked orphaned duplicate account" do
    account_a = Account.create!(
      family: @family,
      name: "Duplicate A",
      balance: 0,
      currency: "USD",
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "checking")
    )

    account_b = Account.create!(
      family: @family,
      name: "Target B",
      balance: 0,
      currency: "USD",
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "savings")
    )

    sfa = @simplefin_item.simplefin_accounts.create!(
      name: "SF For Duplicate",
      account_id: "sf_dup_1",
      account_type: "depository",
      currency: "USD",
      current_balance: 0
    )

    AccountProvider.create!(account: account_a, provider: sfa)

    post link_existing_account_simplefin_items_path, params: {
      account_id: account_b.id,
      simplefin_account_id: sfa.id
    }

    assert_response :see_other

    account_a.reload
    assert_equal "pending_deletion", account_a.status, "expected orphaned duplicate to be hidden after relink"
  end

  # The orphan cleanup's enqueue runs once the relink transaction commits. If it
  # ran inside that transaction, its error would escape the action's rescue
  # after the relink had committed, and the request would fail.
  test "relink still succeeds when the orphan's destroy enqueue fails" do
    account_a = Account.create!(
      family: @family,
      name: "Duplicate A",
      balance: 0,
      currency: "USD",
      accountable: Depository.create!(subtype: "checking")
    )
    account_b = Account.create!(
      family: @family,
      name: "Target B",
      balance: 0,
      currency: "USD",
      accountable: Depository.create!(subtype: "savings")
    )
    sfa = @simplefin_item.simplefin_accounts.create!(
      name: "SF For Duplicate",
      account_id: "sf_dup_enqueue",
      account_type: "depository",
      currency: "USD",
      current_balance: 0
    )
    AccountProvider.create!(account: account_a, provider: sfa)
    DestroyJob.queue_adapter.expects(:enqueue).once.raises(RedisClient::CannotConnectError, "Connection refused")

    post link_existing_account_simplefin_items_path, params: {
      account_id: account_b.id,
      simplefin_account_id: sfa.id
    }

    assert_response :see_other
    assert_equal account_b, AccountProvider.find_by!(provider: sfa).account
    assert_equal "active", account_a.reload.status
  end

  test "should get edit" do
    @simplefin_item.update!(status: :requires_update)
    get edit_simplefin_item_url(@simplefin_item)
    assert_response :success
  end

  test "should update simplefin item with valid token" do
    @simplefin_item.update!(status: :requires_update)

    token = Base64.strict_encode64("https://example.com/claim")

    SimplefinConnectionUpdateJob.expects(:perform_later).with(
      family_id: @family.id,
      old_simplefin_item_id: @simplefin_item.id,
      setup_token: token
    ).once

    patch simplefin_item_url(@simplefin_item), params: {
      simplefin_item: { setup_token: token }
    }

    assert_redirected_to accounts_path
    assert_equal "SimpleFIN connection updated.", flash[:notice]
  end

  test "update rejects a token whose claim URL targets a disallowed address" do
    @simplefin_item.update!(status: :requires_update)
    token = Base64.strict_encode64("http://169.254.169.254/latest/meta-data/")
    SimplefinConnectionUpdateJob.expects(:perform_later).never

    patch simplefin_item_url(@simplefin_item), params: { simplefin_item: { setup_token: token } }

    assert_response :unprocessable_entity
    assert_includes response.body, ERB::Util.html_escape(I18n.t("simplefin_items.update.errors.invalid_token"))
  end

  test "should handle update with invalid token" do
    @simplefin_item.update!(status: :requires_update)

    patch simplefin_item_url(@simplefin_item), params: {
      simplefin_item: { setup_token: "" }
    }

    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("simplefin_items.update.errors.blank_token", default: "Please enter a SimpleFIN setup token")
  end

  # The edit modal sits in turbo-frame#modal, so Turbo swaps in that frame from
  # the response. A stream aimed at the Bank sync panel left the modal as it was.
  test "invalid update from the edit modal shows the error in the modal" do
    @simplefin_item.update!(status: :requires_update)

    patch simplefin_item_url(@simplefin_item),
          params: { simplefin_item: { setup_token: "" } },
          headers: { "Turbo-Frame" => "modal" }

    assert_response :unprocessable_entity
    assert_select "turbo-frame#modal form[action=?]", simplefin_item_path(@simplefin_item)
    assert_select "turbo-frame#modal", text: /#{I18n.t("simplefin_items.update.errors.blank_token")}/
  end

  test "invalid create from the Bank sync panel shows the error in the panel" do
    post simplefin_items_url, params: { source: "panel", simplefin_item: { setup_token: "" } }, as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "simplefin-providers-panel"
    assert_includes response.body, I18n.t("simplefin_items.create.errors.blank_token")
  end

  # The new-connection modal posts to the top of the page, with the same Accept
  # header as the panel, and shows its error in its own template.
  test "invalid create from the new connection modal renders the modal with the error" do
    post simplefin_items_url,
         params: { simplefin_item: { setup_token: "" } },
         headers: { "Accept" => "text/vnd.turbo-stream.html, text/html, application/xhtml+xml" }

    assert_response :unprocessable_entity
    assert_select "turbo-frame#modal form[action=?]", simplefin_items_path
    assert_includes response.body, I18n.t("simplefin_items.create.errors.blank_token")
  end

  test "create with a token that is not an http url shows the invalid token message" do
    token = Base64.strict_encode64("file:///etc/passwd")

    assert_no_difference "SimplefinItem.count" do
      post simplefin_items_url, params: { simplefin_item: { setup_token: token } }
    end

    assert_response :unprocessable_entity
    assert_includes response.body, ERB::Util.html_escape(I18n.t("simplefin_items.create.errors.invalid_token"))
  end

  test "should update simplefin item access_url in place preserving account linkages" do
    @simplefin_item.update!(status: :requires_update)
    original_item_id = @simplefin_item.id

    token = Base64.strict_encode64("https://example.com/claim")

    # Create SimpleFIN accounts linked to Maybe accounts
    simplefin_account1 = @simplefin_item.simplefin_accounts.create!(
      name: "Test Checking",
      account_id: "sf_account_123",
      currency: "USD",
      current_balance: 1000,
      account_type: "depository"
    )
    simplefin_account2 = @simplefin_item.simplefin_accounts.create!(
      name: "Test Savings",
      account_id: "sf_account_456",
      currency: "USD",
      current_balance: 5000,
      account_type: "depository"
    )

    # Create Maybe accounts linked to the SimpleFIN accounts
    maybe_account1 = Account.create!(
      family: @family,
      name: "Checking Account",
      balance: 1000,
      currency: "USD",
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "checking"),
      simplefin_account_id: simplefin_account1.id
    )
    maybe_account2 = Account.create!(
      family: @family,
      name: "Savings Account",
      balance: 5000,
      currency: "USD",
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "savings"),
      simplefin_account_id: simplefin_account2.id
    )

    # Update SimpleFIN accounts to reference the Maybe accounts
    simplefin_account1.update!(account: maybe_account1)
    simplefin_account2.update!(account: maybe_account2)

    # Mock only the external API calls
    mock_provider = mock()
    mock_provider.stubs(:validate_setup_token!)
    mock_provider.expects(:claim_access_url).with(token).returns("https://example.com/new_access")
    Provider::Simplefin.expects(:new).returns(mock_provider).at_least_once

    # Perform the update - job updates access_url and enqueues sync
    perform_enqueued_jobs(only: SimplefinConnectionUpdateJob) do
      patch simplefin_item_url(@simplefin_item), params: {
        simplefin_item: { setup_token: token }
      }
    end

    assert_redirected_to accounts_path
    assert_equal "SimpleFIN connection updated.", flash[:notice]

    # Verify the same SimpleFIN item was updated (not a new one created)
    @simplefin_item.reload
    assert_equal original_item_id, @simplefin_item.id
    assert_equal "https://example.com/new_access", @simplefin_item.access_url
    assert_equal "good", @simplefin_item.status

    # Verify no duplicate SimpleFIN items were created
    assert_equal 1, @family.simplefin_items.count

    # Verify account linkages remain intact
    maybe_account1.reload
    maybe_account2.reload
    assert_equal simplefin_account1.id, maybe_account1.simplefin_account_id
    assert_equal simplefin_account2.id, maybe_account2.simplefin_account_id

    # Verify item is NOT scheduled for deletion (we updated it, not replaced it)
    assert_not @simplefin_item.scheduled_for_deletion?
  end

  test "should preserve account linkages when reconnecting even if accounts change" do
    @simplefin_item.update!(status: :requires_update)
    original_item_id = @simplefin_item.id

    token = Base64.strict_encode64("https://example.com/claim")

    # Create SimpleFIN account linked to Maybe account
    simplefin_account = @simplefin_item.simplefin_accounts.create!(
      name: "Test Checking",
      account_id: "sf_account_123",
      currency: "USD",
      current_balance: 1000,
      account_type: "depository"
    )

    # Create Maybe account linked to the SimpleFIN account
    maybe_account = Account.create!(
      family: @family,
      name: "Checking Account",
      balance: 1000,
      currency: "USD",
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "checking"),
      simplefin_account_id: simplefin_account.id
    )
    simplefin_account.update!(account: maybe_account)

    # Mock only the external API calls
    mock_provider = mock()
    mock_provider.stubs(:validate_setup_token!)
    mock_provider.expects(:claim_access_url).with(token).returns("https://example.com/new_access")
    Provider::Simplefin.expects(:new).returns(mock_provider).at_least_once

    # Perform update - job updates access_url and enqueues sync
    perform_enqueued_jobs(only: SimplefinConnectionUpdateJob) do
      patch simplefin_item_url(@simplefin_item), params: {
        simplefin_item: { setup_token: token }
      }
    end

    assert_redirected_to accounts_path

    # Verify item was updated in place
    @simplefin_item.reload
    assert_equal original_item_id, @simplefin_item.id
    assert_equal "https://example.com/new_access", @simplefin_item.access_url

    # Verify account linkage remains intact (linkage preserved regardless of sync results)
    maybe_account.reload
    simplefin_account.reload
    assert_equal simplefin_account.id, maybe_account.simplefin_account_id
    assert_equal maybe_account, simplefin_account.current_account

    # Item is NOT scheduled for deletion (we updated it, not replaced it)
    assert_not @simplefin_item.scheduled_for_deletion?
  end

  test "select_existing_account renders empty-state modal when no simplefin accounts exist" do
    account = accounts(:depository)

    get select_existing_account_simplefin_items_url(account_id: account.id)
    assert_response :success
    assert_includes @response.body, "No SimpleFIN accounts found for this family."
  end

  test "select_existing_account lists simplefin accounts even when they are already linked" do
    account = accounts(:depository)

    sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Linked SF",
      account_id: "sf_linked_123",
      currency: "USD",
      current_balance: 10,
      account_type: "depository"
    )

    linked_account = Account.create!(
      family: @family,
      name: "Existing Linked Account",
      currency: "USD",
      balance: 0,
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "checking")
    )
    # Model the pre-relink state: the provider account is linked to a newly set up duplicate
    # via the legacy FK, and may also have an AccountProvider.
    linked_account.update!(simplefin_account_id: sfa.id)
    sfa.update!(account: linked_account)
    AccountProvider.create!(account: linked_account, provider: sfa)

    get select_existing_account_simplefin_items_url(account_id: account.id)
    assert_response :success
    assert_includes @response.body, "Linked SF"
    assert_includes @response.body, "Currently linked to: Existing Linked Account"
  end

  test "select_existing_account hides simplefin accounts after they have been relinked" do
    account = accounts(:depository)

    sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Relinked SF",
      account_id: "sf_relinked_123",
      currency: "USD",
      current_balance: 10,
      account_type: "depository"
    )

    # Simulate post-relink state: legacy link cleared, AccountProvider exists.
    linked_account = Account.create!(
      family: @family,
      name: "Final Linked Account",
      currency: "USD",
      balance: 0,
      accountable_type: "Depository",
      accountable: Depository.create!(subtype: "checking")
    )
    AccountProvider.create!(account: linked_account, provider: sfa)

    get select_existing_account_simplefin_items_url(account_id: account.id)
    assert_response :success
    refute_includes @response.body, "Relinked SF"
  end
  test "destroy should unlink provider links and legacy fk" do
    # Create SFA and linked Account with AccountProvider
    sfa = @simplefin_item.simplefin_accounts.create!(name: "Linked", account_id: "sf_link_1", currency: "USD", current_balance: 1, account_type: "depository")
    acct = Account.create!(family: @family, name: "Manual A", currency: "USD", balance: 0, accountable_type: "Depository", accountable: Depository.create!(subtype: "checking"), simplefin_account_id: sfa.id)
    AccountProvider.create!(account: acct, provider_type: "SimplefinAccount", provider_id: sfa.id)

    delete simplefin_item_url(@simplefin_item)
    assert_redirected_to accounts_path

    # Links are removed immediately even though deletion is scheduled
    assert_nil acct.reload.simplefin_account_id
    assert_equal 0, AccountProvider.where(provider_type: "SimplefinAccount", provider_id: sfa.id).count
  end


  test "complete_account_setup creates accounts only for truly unlinked SFAs" do
    # Linked SFA (should be ignored by setup)
    linked_sfa = @simplefin_item.simplefin_accounts.create!(name: "Linked", account_id: "sf_l_1", currency: "USD", current_balance: 5, account_type: "depository")
    linked_acct = Account.create!(family: @family, name: "Already Linked", currency: "USD", balance: 0, accountable_type: "Depository", accountable: Depository.create!(subtype: "savings"))
    linked_sfa.update!(account: linked_acct)

    # Unlinked SFA (should be created via setup)
    unlinked_sfa = @simplefin_item.simplefin_accounts.create!(name: "New CC", account_id: "sf_cc_1", currency: "USD", current_balance: -20, account_type: "credit")

    post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
      account_types: { unlinked_sfa.id => "CreditCard" },
      account_subtypes: { unlinked_sfa.id => "credit_card" },
      sync_start_date: Date.today.to_s
    }

    assert_redirected_to accounts_path
    assert_not @simplefin_item.reload.pending_account_setup

    # Linked one unchanged, unlinked now has an account
    linked_sfa.reload
    unlinked_sfa.reload
    # The previously linked SFA should still point to the same Maybe account via legacy FK or provider link
    assert_equal linked_acct.id, linked_sfa.account&.id
    # The newly created account for the unlinked SFA should now exist
    assert_not_nil unlinked_sfa.account_id
  end
  test "update redirects to accounts after setup without forcing a modal" do
    @simplefin_item.update!(status: :requires_update)

    token = Base64.strict_encode64("https://example.com/claim")

    SimplefinConnectionUpdateJob.expects(:perform_later).with(
      family_id: @family.id,
      old_simplefin_item_id: @simplefin_item.id,
      setup_token: token
    ).once

    patch simplefin_item_url(@simplefin_item), params: { simplefin_item: { setup_token: token } }

    assert_redirected_to accounts_path
  end

  test "create does not auto-open when no candidates or unlinked" do
    # Mock provider interactions for item creation (no immediate account import on create)
    mock_provider = mock()
    token = Base64.strict_encode64("https://example.com/claim")
    mock_provider.expects(:claim_access_url).with(token).returns("https://example.com/new_access")
    Provider::Simplefin.expects(:new).returns(mock_provider).at_least_once

    post simplefin_items_url, params: { simplefin_item: { setup_token: token } }

    assert_response :redirect
    uri = URI(response.redirect_url)
    assert_equal "/accounts", uri.path
    q = Rack::Utils.parse_nested_query(uri.query)
    assert !q.key?("open_relink_for"), "did not expect auto-open when nothing actionable"
  end

  test "update does not auto-open when no SFAs present" do
    @simplefin_item.update!(status: :requires_update)

    token = Base64.strict_encode64("https://example.com/claim")

    SimplefinConnectionUpdateJob.expects(:perform_later).with(
      family_id: @family.id,
      old_simplefin_item_id: @simplefin_item.id,
      setup_token: token
    ).once

    patch simplefin_item_url(@simplefin_item), params: { simplefin_item: { setup_token: token } }

    assert_response :redirect
    uri = URI(response.redirect_url)
    assert_equal "/accounts", uri.path
    q = Rack::Utils.parse_nested_query(uri.query)
    assert !q.key?("open_relink_for"), "did not expect auto-open when update produced no SFAs/candidates"
  end

  # Replacement detection prompt (surfaces on the SimpleFIN card when the
  # importer's ReplacementDetector has persisted suggestions on sync_stats).

  test "replacement prompt renders on accounts index when suggestions are persisted" do
    # Create the two sfas the detector would flag
    old_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Citi-3831", account_id: "sf_3831",
      currency: "USD", account_type: "credit", current_balance: 0,
      org_data: { "name" => "Citibank" },
      raw_transactions_payload: [
        { "id" => "t", "transacted_at" => 90.days.ago.to_i, "posted" => 90.days.ago.to_i, "amount" => "-5" }
      ]
    )
    sure_account = Account.create!(
      family: @family,
      name: "Citi Double Cash Card-3831",
      balance: 0, currency: "USD",
      accountable: CreditCard.create!(subtype: "credit_card")
    )
    AccountProvider.create!(account: sure_account, provider: old_sfa)

    new_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Citi-2879", account_id: "sf_2879",
      currency: "USD", account_type: "credit", current_balance: -1200,
      org_data: { "name" => "Citibank" },
      raw_transactions_payload: [
        { "id" => "n", "transacted_at" => 2.days.ago.to_i, "posted" => 2.days.ago.to_i, "amount" => "-100" }
      ]
    )

    # Persist a suggestion on the latest sync
    sync = @simplefin_item.syncs.create!(status: :completed, sync_stats: {
      "replacement_suggestions" => [
        {
          "dormant_sfa_id" => old_sfa.id,
          "active_sfa_id" => new_sfa.id,
          "sure_account_id" => sure_account.id,
          "institution_name" => "Citibank",
          "dormant_account_name" => "Citi-3831",
          "active_account_name" => "Citi-2879",
          "confidence" => "high"
        }
      ]
    })
    sync.update_column(:created_at, Time.current)

    get accounts_url
    assert_response :success
    assert_match(/Citibank card may have been replaced/, response.body)
    assert_match(/Citi Double Cash Card-3831/, response.body)
    assert_match(/Relink to new card/, response.body)
  end

  test "replacement prompt is suppressed once the relink has been applied" do
    old_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Citi-3831", account_id: "sf_3831_applied",
      currency: "USD", account_type: "credit", current_balance: 0,
      org_data: { "name" => "Citibank" },
      raw_transactions_payload: [
        { "id" => "t", "transacted_at" => 90.days.ago.to_i, "posted" => 90.days.ago.to_i, "amount" => "-5" }
      ]
    )
    sure_account = Account.create!(
      family: @family,
      name: "Citi Double Cash Card-3831 (applied)",
      balance: 0, currency: "USD",
      accountable: CreditCard.create!(subtype: "credit_card")
    )
    new_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Citi-2879", account_id: "sf_2879_applied",
      currency: "USD", account_type: "credit", current_balance: -1200,
      org_data: { "name" => "Citibank" },
      raw_transactions_payload: [
        { "id" => "n", "transacted_at" => 2.days.ago.to_i, "posted" => 2.days.ago.to_i, "amount" => "-100" }
      ]
    )
    # Simulate the post-relink state: new_sfa is now linked to the Sure account,
    # old_sfa is unlinked. sync_stats still carries the stale suggestion.
    AccountProvider.create!(account: sure_account, provider: new_sfa)
    sync = @simplefin_item.syncs.create!(status: :completed, sync_stats: {
      "replacement_suggestions" => [
        {
          "dormant_sfa_id" => old_sfa.id,
          "active_sfa_id" => new_sfa.id,
          "sure_account_id" => sure_account.id,
          "institution_name" => "Citibank",
          "dormant_account_name" => "Citi-3831",
          "active_account_name" => "Citi-2879",
          "confidence" => "high"
        }
      ]
    })
    sync.update_column(:created_at, Time.current)

    get accounts_url
    assert_response :success
    refute_match(/Citibank card may have been replaced/, response.body,
      "banner should disappear once the relink has landed on the new sfa")
  end

  test "dismissing a replacement suggestion hides the banner for that pair" do
    old_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Citi-3831", account_id: "sf_3831_dismiss",
      currency: "USD", account_type: "credit", current_balance: 0,
      org_data: { "name" => "Citibank" },
      raw_transactions_payload: [
        { "id" => "t", "transacted_at" => 90.days.ago.to_i, "posted" => 90.days.ago.to_i, "amount" => "-5" }
      ]
    )
    sure_account = Account.create!(
      family: @family, name: "Citi Double Cash Card-3831 (dismiss)",
      balance: 0, currency: "USD",
      accountable: CreditCard.create!(subtype: "credit_card")
    )
    AccountProvider.create!(account: sure_account, provider: old_sfa)
    new_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Citi-2879", account_id: "sf_2879_dismiss",
      currency: "USD", account_type: "credit", current_balance: -1200,
      org_data: { "name" => "Citibank" },
      raw_transactions_payload: [
        { "id" => "n", "transacted_at" => 2.days.ago.to_i, "posted" => 2.days.ago.to_i, "amount" => "-100" }
      ]
    )
    sync = @simplefin_item.syncs.create!(status: :completed, sync_stats: {
      "replacement_suggestions" => [
        {
          "dormant_sfa_id" => old_sfa.id,
          "active_sfa_id" => new_sfa.id,
          "sure_account_id" => sure_account.id,
          "institution_name" => "Citibank",
          "confidence" => "high"
        }
      ]
    })
    sync.update_column(:created_at, Time.current)

    # Banner is present before dismissal
    get accounts_url
    assert_match(/Citibank card may have been replaced/, response.body)

    # Dismiss — pair key (dormant + active)
    post dismiss_replacement_suggestion_simplefin_item_path(@simplefin_item), params: {
      dormant_sfa_id: old_sfa.id,
      active_sfa_id: new_sfa.id
    }
    sync.reload
    assert_includes Array(sync.sync_stats["dismissed_replacement_suggestions"]),
                    "#{old_sfa.id}:#{new_sfa.id}"

    # Banner is gone after dismissal
    get accounts_url
    refute_match(/Citibank card may have been replaced/, response.body,
      "banner should not render for a dismissed pair")
  end

  test "replacement prompt relink button successfully swaps AccountProvider" do
    old_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Old", account_id: "o1", currency: "USD",
      account_type: "credit", current_balance: 0
    )
    new_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "New", account_id: "n1", currency: "USD",
      account_type: "credit", current_balance: -500
    )
    sure_account = Account.create!(
      family: @family, name: "Citi", balance: 0, currency: "USD",
      accountable: CreditCard.create!(subtype: "credit_card")
    )
    AccountProvider.create!(account: sure_account, provider: old_sfa)

    # The relink button posts to link_existing_account just like the modal does
    post link_existing_account_simplefin_items_path, params: {
      account_id: sure_account.id,
      simplefin_account_id: new_sfa.id
    }

    sure_account.reload
    sf_aps = sure_account.account_providers.where(provider_type: "SimplefinAccount")
    assert_equal 1, sf_aps.count
    assert_equal new_sfa.id, sf_aps.first.provider_id
  end

  # Same-provider relink tests (Bug #3 — allow SimpleFIN-to-SimpleFIN swap without unlink dance)

  test "link_existing_account allows relink when account is already SimpleFIN-linked via AccountProvider" do
    # @account currently linked to sfa_old (fraud-replaced card). User picks sfa_new.
    account = Account.create!(
      family: @family,
      name: "Citi Double Cash",
      balance: 0,
      currency: "USD",
      accountable: CreditCard.create!(subtype: "credit_card")
    )
    sfa_old = @simplefin_item.simplefin_accounts.create!(
      name: "Citi Card-OLD",
      account_id: "sf_citi_old",
      currency: "USD",
      account_type: "credit",
      current_balance: 0
    )
    sfa_new = @simplefin_item.simplefin_accounts.create!(
      name: "Citi Card-NEW",
      account_id: "sf_citi_new",
      currency: "USD",
      account_type: "credit",
      current_balance: -100
    )
    AccountProvider.create!(account: account, provider: sfa_old)

    post link_existing_account_simplefin_items_path, params: {
      account_id: account.id,
      simplefin_account_id: sfa_new.id
    }

    assert_response :see_other

    # The SimpleFIN link should now point at sfa_new
    account.reload
    sf_providers = account.account_providers.where(provider_type: "SimplefinAccount")
    assert_equal 1, sf_providers.count, "should have exactly one SimpleFIN link after relink"
    assert_equal sfa_new.id, sf_providers.first.provider_id

    # Old AccountProvider for sfa_old on this account is detached
    refute AccountProvider.exists?(account_id: account.id, provider: sfa_old),
      "old SimpleFIN AccountProvider for this account should be detached"
  end

  test "link_existing_account allows relink when account has only legacy simplefin_account_id FK" do
    account = Account.create!(
      family: @family,
      name: "Citi Double Cash",
      balance: 0,
      currency: "USD",
      accountable: CreditCard.create!(subtype: "credit_card")
    )
    sfa_old = @simplefin_item.simplefin_accounts.create!(
      name: "Citi Card-OLD",
      account_id: "sf_citi_old2",
      currency: "USD",
      account_type: "credit",
      current_balance: 0
    )
    sfa_new = @simplefin_item.simplefin_accounts.create!(
      name: "Citi Card-NEW",
      account_id: "sf_citi_new2",
      currency: "USD",
      account_type: "credit",
      current_balance: -100
    )
    account.update!(simplefin_account_id: sfa_old.id)

    post link_existing_account_simplefin_items_path, params: {
      account_id: account.id,
      simplefin_account_id: sfa_new.id
    }

    assert_response :see_other
    account.reload
    assert_nil account.simplefin_account_id, "legacy SimpleFIN FK should be cleared"
    assert_equal sfa_new.id,
      account.account_providers.where(provider_type: "SimplefinAccount").first&.provider_id
  end

  # The receiving account's SimpleFIN link is read, then the old one is
  # removed. Here another relink changes it right after that first read: it
  # moves the old link to a third account, or links an account that had none.
  # The removal must act on the link as it is by then.
  test "link_existing_account keeps an outgoing link that moved to another account after it was read" do
    account, sfa_old, sfa_new = simplefin_replacement_link("moved")
    third_account = Account.create!(family: @family, owner: users(:family_admin), name: "Citi Joint", balance: 0,
                                    currency: "USD", accountable: CreditCard.create!(subtype: "credit_card"))

    after_first_link_read_of(account, -> { AccountProvider.where(provider: sfa_old).update_all(account_id: third_account.id) }) do
      post link_existing_account_simplefin_items_path, params: { account_id: account.id, simplefin_account_id: sfa_new.id }
    end

    assert_response :see_other
    assert_equal [ third_account.id ], AccountProvider.where(provider: sfa_old).pluck(:account_id)
    assert_equal [ account.id ], AccountProvider.where(provider: sfa_new).pluck(:account_id)
  end

  # An account holds one SimpleFIN link at most (unique on account and
  # provider type), so a link that arrives after the first read has to go
  # before the new one is saved, or the save is refused.
  test "link_existing_account replaces a SimpleFIN link added to the account after its links were read" do
    account = Account.create!(family: @family, owner: users(:family_admin), name: "Citi added", balance: 0,
                              currency: "USD", accountable: CreditCard.create!(subtype: "credit_card"))
    sfa_new = @simplefin_item.simplefin_accounts.create!(name: "Citi Card-NEW", account_id: "sf_added_new", currency: "USD",
                                                         account_type: "credit", current_balance: -100)
    sfa_added = @simplefin_item.simplefin_accounts.create!(name: "Citi Card-ADDED", account_id: "sf_added_late", currency: "USD",
                                                           account_type: "credit", current_balance: 0)

    # An insert on the raw connection is the same session, but it bypasses
    # ActiveRecord's query cache invalidation; with lock! stubbed nothing
    # reloads a record, which would clear the cache.
    add_link_elsewhere = lambda do
      ActiveRecord::Base.lease_connection.raw_connection.exec_params(
        "INSERT INTO account_providers (account_id, provider_type, provider_id, created_at, updated_at) " \
        "VALUES ($1, 'SimplefinAccount', $2, now(), now())", [ account.id, sfa_added.id ]
      )
    end
    SimplefinAccount.any_instance.stubs(:lock!).returns(true)
    queries = []
    collect = lambda do |*, payload|
      binds = payload[:type_casted_binds]
      binds = binds.call if binds.respond_to?(:call)
      queries << [ payload[:sql].squish, Array(binds).map(&:to_s) ]
    end

    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
      after_first_link_read_of(account, add_link_elsewhere) do
        post link_existing_account_simplefin_items_path, params: { account_id: account.id, simplefin_account_id: sfa_new.id }
      end
    end

    assert_response :see_other
    assert_equal [ sfa_new.id ], account.account_providers.where(provider_type: "SimplefinAccount").pluck(:provider_id)
    late_lock_at = queries.index { |sql, binds| sql.match?(/FROM "simplefin_accounts" .*FOR UPDATE\z/) && binds.include?(sfa_added.id) }
    link_removed_at = queries.index { |sql, _| sql.start_with?(%(DELETE FROM "account_providers")) }
    assert late_lock_at, "the SimpleFIN account linked late is never locked"
    assert_operator late_lock_at, :<, link_removed_at
  end

  # Locking a link that arrived late can take rows out of id order, which
  # another relink can meet in the opposite order. Postgres then aborts one of
  # the two, and that one is told to try again with nothing changed.
  test "link_existing_account answers a lock deadlock with a retry message and changes nothing" do
    account, sfa_old, sfa_new = simplefin_replacement_link("deadlock")
    SimplefinItemsController.any_instance.stubs(:lock_simplefin_accounts!).raises(ActiveRecord::Deadlocked)

    post link_existing_account_simplefin_items_path, params: { account_id: account.id, simplefin_account_id: sfa_new.id }

    assert_redirected_to account_path(account)
    assert_equal I18n.t("simplefin_items.link_existing_account.errors.busy"), flash[:alert]
    assert_equal [ account.id ], AccountProvider.where(provider: sfa_old).pluck(:account_id)
    assert_empty AccountProvider.where(provider: sfa_new)
  end

  # The account being replaced keeps its own link when the relink is refused.
  test "link_existing_account keeps both links when write access to the target was lost before the lock" do
    account = provider_link_member_account("full_control")
    holder = provider_link_admin_account
    sfa_old, sfa_new = %w[old new].map do |label|
      @simplefin_item.simplefin_accounts.create!(name: "SF #{label}", account_id: "sf_downgraded_#{label}", currency: "USD",
                                                 account_type: "depository", current_balance: 0)
    end
    AccountProvider.create!(account: account, provider: sfa_old)
    AccountProvider.create!(account: holder, provider: sfa_new)
    ApplicationController.any_instance.stubs(:require_relinkable_provider_account!).with do |*|
      AccountShare.where(account: account).update_all(permission: "read_write")
      true
    end.returns(true)

    post link_existing_account_simplefin_items_path, params: { account_id: account.id, simplefin_account_id: sfa_new.id }

    assert_redirected_to accounts_path
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert_equal [ account.id ], AccountProvider.where(provider: sfa_old).pluck(:account_id)
    assert_equal [ holder.id ], AccountProvider.where(provider: sfa_new).pluck(:account_id)
  end

  # relinking runs inside the transaction that holds the SimpleFIN locks. A
  # relink it refuses under the lock must still roll back its own work.
  test "link_existing_account rolls back a relink refused under the lock" do
    holder = provider_link_member_account(nil)
    sfa = @simplefin_item.simplefin_accounts.create!(name: "SF Refused", account_id: "sf_refused_under_lock", currency: "USD",
                                                     account_type: "depository", current_balance: 0)
    AccountProvider.create!(account: holder, provider: sfa)
    target_account = provider_link_admin_account
    ApplicationController.any_instance.stubs(:require_relinkable_provider_account!).returns(true)
    statements = []
    collect = ->(*, payload) { statements << payload[:sql].squish }

    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
      post link_existing_account_simplefin_items_path, params: { account_id: target_account.id, simplefin_account_id: sfa.id }
    end

    assert_redirected_to accounts_path
    assert_equal [ holder.id ], AccountProvider.where(provider: sfa).pluck(:account_id)
    relink_lock_at = statements.rindex { |sql| sql.match?(/FROM "simplefin_accounts" .*FOR UPDATE/) }
    assert statements[relink_lock_at..].any? { |sql| sql.start_with?("ROLLBACK TO SAVEPOINT") },
           "the refused relink's transaction is not rolled back"
  end

  # Two relinks that cross (A takes B's SimpleFIN account while B takes A's)
  # would deadlock if each locked its incoming account and then its outgoing
  # one. Both are locked in one statement, in id order, before any link is
  # removed, so crossed relinks queue on the same first row.
  test "link_existing_account locks the incoming and outgoing SimpleFIN accounts together, in id order" do
    account, sfa_old, sfa_new = simplefin_replacement_link("ordered")
    queries = []
    collect = lambda do |*, payload|
      binds = payload[:type_casted_binds]
      binds = binds.call if binds.respond_to?(:call)
      queries << [ payload[:sql].squish, Array(binds).map(&:to_s) ]
    end

    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
      post link_existing_account_simplefin_items_path, params: { account_id: account.id, simplefin_account_id: sfa_new.id }
    end

    assert_response :see_other
    first_lock_at = queries.index { |sql, _| sql.match?(/FROM "simplefin_accounts" .*FOR UPDATE\z/) }
    link_removed_at = queries.index { |sql, _| sql.start_with?(%(DELETE FROM "account_providers")) }
    assert first_lock_at, "no SimpleFIN account is locked"
    assert link_removed_at, "the old link is never removed"
    assert_operator first_lock_at, :<, link_removed_at
    lock_sql, lock_ids = queries[first_lock_at]
    assert_equal [ sfa_old.id, sfa_new.id ].sort, (lock_ids & [ sfa_old.id, sfa_new.id ]).sort,
                 "the first lock does not take both SimpleFIN accounts"
    assert_includes lock_sql, %(ORDER BY "simplefin_accounts"."id" ASC)
  end

  test "link_existing_account rejects when account is linked to a foreign provider (Plaid)" do
    account = Account.create!(
      family: @family,
      name: "Plaid-Linked",
      balance: 0,
      currency: "USD",
      accountable: Depository.create!(subtype: "checking")
    )
    plaid_item = PlaidItem.create!(family: @family, name: "Plaid Conn", access_token: "t", plaid_id: "p")
    plaid_acct = PlaidAccount.create!(
      plaid_item: plaid_item,
      plaid_id: "p_acct_1",
      name: "Plaid A",
      plaid_type: "depository",
      currency: "USD",
      current_balance: 0
    )
    AccountProvider.create!(account: account, provider: plaid_acct)

    sfa = @simplefin_item.simplefin_accounts.create!(
      name: "SF-Target",
      account_id: "sf_target_1",
      currency: "USD",
      account_type: "depository",
      current_balance: 100
    )

    post link_existing_account_simplefin_items_path, params: {
      account_id: account.id,
      simplefin_account_id: sfa.id
    }

    # Should NOT have attached the SimpleFIN provider
    account.reload
    assert_empty account.account_providers.where(provider_type: "SimplefinAccount")
    # Plaid link should remain intact
    assert account.account_providers.where(provider_type: "PlaidAccount").exists?
  end

  # Activity badge tests (helps users distinguish live vs replaced/closed cards during setup)

  test "setup_accounts renders recent-transactions badge for active sfa" do
    @simplefin_item.simplefin_accounts.create!(
      name: "Active Card",
      account_id: "active_card_1",
      currency: "USD",
      account_type: "credit",
      current_balance: -123.45,
      raw_transactions_payload: [
        { "id" => "t1", "transacted_at" => 3.days.ago.to_i, "posted" => 3.days.ago.to_i, "amount" => "-10" },
        { "id" => "t2", "transacted_at" => 10.days.ago.to_i, "posted" => 10.days.ago.to_i, "amount" => "-20" }
      ]
    )

    get setup_accounts_simplefin_item_url(@simplefin_item)
    assert_response :success
    assert_match(/2 transactions.*3 days ago/, response.body,
      "expected active sfa to show recent transaction count and last activity")
  end

  test "setup_accounts renders 'likely closed' warning for dormant+zero-balance sfa" do
    @simplefin_item.simplefin_accounts.create!(
      name: "Dead Card",
      account_id: "dead_card_1",
      currency: "USD",
      account_type: "credit",
      current_balance: 0,
      raw_transactions_payload: [
        { "id" => "old", "transacted_at" => 120.days.ago.to_i, "posted" => 120.days.ago.to_i, "amount" => "-5" }
      ]
    )

    get setup_accounts_simplefin_item_url(@simplefin_item)
    assert_response :success
    assert_match(/closed or replaced card/, response.body,
      "expected dormant+zero-balance sfa to show closed/replaced warning")
  end

  test "setup_accounts renders 'no transactions imported' for empty sfa" do
    @simplefin_item.simplefin_accounts.create!(
      name: "Brand New Card",
      account_id: "fresh_card_1",
      currency: "USD",
      account_type: "credit",
      current_balance: 0,
      raw_transactions_payload: []
    )

    get setup_accounts_simplefin_item_url(@simplefin_item)
    assert_response :success
    assert_match(/No transactions imported yet/, response.body)
  end

  test "setup_accounts renders 'dormant but has balance' as plain text not warning" do
    # Legitimate dormant case: HSA/savings account with real balance but no recent activity.
    # Should NOT be flagged as likely-closed because the balance is non-trivial.
    @simplefin_item.simplefin_accounts.create!(
      name: "Dormant HSA",
      account_id: "dormant_hsa_1",
      currency: "USD",
      account_type: "investment",
      current_balance: 5432.10,
      raw_transactions_payload: [
        { "id" => "old", "transacted_at" => 120.days.ago.to_i, "posted" => 120.days.ago.to_i, "amount" => "100" }
      ]
    )

    get setup_accounts_simplefin_item_url(@simplefin_item)
    assert_response :success
    assert_match(/No activity in 120 days/, response.body)
    refute_match(/closed or replaced card/, response.body,
      "dormant accounts with real balances should not be marked as closed")
  end

  # Stale account detection and handling tests

  test "setup_accounts detects stale accounts not in upstream API" do
    # Create a linked SimpleFIN account
    linked_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Old Bitcoin",
      account_id: "stale_btc_123",
      currency: "USD",
      current_balance: 0,
      account_type: "crypto"
    )
    linked_account = Account.create!(
      family: @family,
      name: "Old Bitcoin",
      balance: 0,
      currency: "USD",
      accountable: Crypto.create!
    )
    linked_sfa.update!(account: linked_account)
    linked_account.update!(simplefin_account_id: linked_sfa.id)

    # Set raw_payload to simulate upstream API response WITHOUT the stale account
    @simplefin_item.update!(raw_payload: {
      accounts: [
        { id: "active_cash_456", name: "Cash", balance: 1000, currency: "USD" }
      ]
    })

    get setup_accounts_simplefin_item_url(@simplefin_item)
    assert_response :success

    # Should detect the stale account
    assert_includes response.body, "Accounts No Longer in SimpleFIN"
    assert_includes response.body, "Old Bitcoin"
  end

  test "complete_account_setup deletes stale account when delete action selected" do
    # Create a linked SimpleFIN account that will be stale
    stale_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Stale Account",
      account_id: "stale_123",
      currency: "USD",
      current_balance: 0,
      account_type: "depository"
    )
    stale_account = Account.create!(
      family: @family,
      name: "Stale Account",
      balance: 0,
      currency: "USD",
      accountable: Depository.create!(subtype: "checking")
    )
    stale_sfa.update!(account: stale_account)
    stale_account.update!(simplefin_account_id: stale_sfa.id)

    # Add a transaction to the account
    Entry.create!(
      account: stale_account,
      name: "Test Transaction",
      amount: 100,
      currency: "USD",
      date: Date.today,
      entryable: Transaction.create!
    )

    # Set raw_payload without the stale account
    upstream_accounts!

    assert_difference [ "Account.count", "SimplefinAccount.count", "Entry.count" ], -1 do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: {
          stale_sfa.id => { action: "delete" }
        }
      }
    end

    assert_redirected_to accounts_path
  end

  test "complete_account_setup moves transactions when move action selected" do
    # Create source (stale) account
    stale_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Bitcoin",
      account_id: "stale_btc",
      currency: "USD",
      current_balance: 0,
      account_type: "crypto"
    )
    stale_account = Account.create!(
      family: @family,
      name: "Bitcoin",
      balance: 0,
      currency: "USD",
      accountable: Crypto.create!
    )
    stale_sfa.update!(account: stale_account)
    stale_account.update!(simplefin_account_id: stale_sfa.id)

    # Create target account (active)
    target_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Cash",
      account_id: "active_cash",
      currency: "USD",
      current_balance: 1000,
      account_type: "depository"
    )
    target_account = Account.create!(
      family: @family,
      name: "Cash",
      balance: 1000,
      currency: "USD",
      accountable: Depository.create!(subtype: "checking")
    )
    target_sfa.update!(account: target_account)
    target_account.update!(simplefin_account_id: target_sfa.id)
    target_sfa.ensure_account_provider!

    # Add transactions to stale account
    entry1 = Entry.create!(
      account: stale_account,
      name: "P2P Transfer",
      amount: 300,
      currency: "USD",
      date: Date.today,
      entryable: Transaction.create!
    )
    entry2 = Entry.create!(
      account: stale_account,
      name: "Another Transfer",
      amount: 200,
      currency: "USD",
      date: Date.today - 1,
      entryable: Transaction.create!
    )

    # Set raw_payload with only the target account (stale account missing)
    @simplefin_item.update!(raw_payload: {
      accounts: [
        { id: "active_cash", name: "Cash", balance: 1000, currency: "USD" }
      ]
    })

    # Stale account should be deleted, target account should gain entries
    assert_difference "Account.count", -1 do
      assert_difference "SimplefinAccount.count", -1 do
        post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
          stale_account_actions: {
            stale_sfa.id => { action: "move", target_account_id: target_account.id }
          }
        }
      end
    end

    assert_redirected_to accounts_path

    # Verify transactions were moved to target account
    entry1.reload
    entry2.reload
    assert_equal target_account.id, entry1.account_id
    assert_equal target_account.id, entry2.account_id
  end

  test "moving a stale account keeps its stock plan grants, and stops when the target can't hold them" do
    stale, brokerage, checking = {
      "Old plan" => Investment.new(subtype: "stock_plan"), "New plan" => Investment.new, "Checking" => Depository.new
    }.map do |name, accountable|
      sfa = @simplefin_item.simplefin_accounts.create!(name: name, account_id: name, currency: "USD", current_balance: 0, account_type: "investment")
      account = Account.create!(family: @family, name: name, balance: 0, currency: "USD", accountable: accountable, simplefin_account_id: sfa.id)
      sfa.update!(account: account)
      sfa.ensure_account_provider!
      account
    end
    grant = stale.equity_grants.create!(ticker: "ACME")
    grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 60)
    @simplefin_item.update!(raw_payload: { accounts: [ { id: "New plan" }, { id: "Checking" } ] })
    move_to = ->(target) do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale.simplefin_account_id => { action: "move", target_account_id: target.id } }
      }
    end

    assert_no_difference("Account.count") { move_to.(checking) }
    assert_equal stale, grant.reload.account

    # Locked before its grants are read, so one can't be added and then deleted with it.
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      assert_difference("Account.count", -1) { move_to.(brokerage) }
    end
    locked = queries.index { |sql| sql.match?(/FROM "accounts".*FOR UPDATE/) }
    assert locked && locked < queries.index { |sql| sql.match?(/SELECT "equity_grants"\.\*/) }
    assert_equal [ brokerage, 1 ], [ grant.reload.account, grant.vests.count ]
  end

  test "complete_account_setup skips stale account when skip action selected" do
    # Create a linked SimpleFIN account that will be stale
    stale_sfa = @simplefin_item.simplefin_accounts.create!(
      name: "Stale Account",
      account_id: "stale_skip",
      currency: "USD",
      current_balance: 0,
      account_type: "depository"
    )
    stale_account = Account.create!(
      family: @family,
      name: "Stale Account",
      balance: 0,
      currency: "USD",
      accountable: Depository.create!(subtype: "checking")
    )
    stale_sfa.update!(account: stale_account)
    stale_account.update!(simplefin_account_id: stale_sfa.id)

    upstream_accounts!

    assert_no_difference [ "Account.count", "SimplefinAccount.count" ] do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: {
          stale_sfa.id => { action: "skip" }
        }
      }
    end

    assert_redirected_to accounts_path
    # Account and SimplefinAccount should still exist
    assert Account.exists?(stale_account.id)
    assert SimplefinAccount.exists?(stale_sfa.id)
  end
  # The stale-account actions delete an account, or move its entries into
  # another account and then delete it. Deleting an account is its owner's
  # (AccountPolicy#destroy?), so neither write access nor the admin role is
  # enough for the source; a move's target needs write access.
  test "complete_account_setup does not delete a stale account the admin cannot write" do
    stale_sfa, stale_account = stale_member_link(:read_write, account_id: "stale_rw_delete")

    assert_no_difference [ "Account.count", "SimplefinAccount.count" ] do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "delete" } }
      }
    end

    assert_redirected_to accounts_path
    assert Account.exists?(stale_account.id)
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  test "complete_account_setup does not delete a stale account shared with full control" do
    stale_sfa, stale_account = stale_member_link(:full_control, account_id: "stale_fc_delete")

    assert_no_difference [ "Account.count", "SimplefinAccount.count" ] do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "delete" } }
      }
    end

    assert Account.exists?(stale_account.id)
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  test "complete_account_setup deletes a stale account the admin owns" do
    stale_sfa, stale_account = stale_owned_link(account_id: "stale_own_delete")

    assert_difference [ "Account.count", "SimplefinAccount.count" ], -1 do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "delete" } }
      }
    end

    assert_not Account.exists?(stale_account.id)
  end

  # Destroying the SimpleFIN account unlinks the account its legacy key names
  # as well as the one its AccountProvider names.
  test "complete_account_setup does not delete a stale account whose other holder the admin cannot write" do
    stale_sfa, stale_account = stale_owned_link(account_id: "stale_split_holders")
    _other_sfa, legacy_holder = stale_member_link(:read_only, account_id: "stale_split_legacy")
    stale_account.update!(simplefin_account_id: nil)
    legacy_holder.update!(simplefin_account_id: stale_sfa.id)
    AccountProvider.create!(account: stale_account, provider: stale_sfa)
    assert_equal [ stale_account, legacy_holder ], [ stale_sfa.reload.current_account, stale_sfa.account ]

    assert_no_difference [ "Account.count", "SimplefinAccount.count", "AccountProvider.count" ] do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "delete" } }
      }
    end

    assert_equal stale_sfa.id, legacy_holder.reload.simplefin_account_id
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  test "complete_account_setup does not move a stale account the admin cannot write" do
    stale_sfa, stale_account = stale_member_link(:read_write, account_id: "stale_rw_source")
    _target_sfa, target_account = stale_owned_link(account_id: "active_own_target", stale: false)
    entry = stale_link_entry(stale_account)

    assert_no_difference [ "Account.count", "SimplefinAccount.count" ] do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "move", target_account_id: target_account.id } }
      }
    end

    assert_equal stale_account.id, entry.reload.account_id
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  test "complete_account_setup does not move a stale account shared with full control" do
    stale_sfa, stale_account = stale_member_link(:full_control, account_id: "stale_fc_source")
    _target_sfa, target_account = stale_owned_link(account_id: "active_own_fc_target", stale: false)
    entry = stale_link_entry(stale_account)

    assert_no_difference [ "Account.count", "SimplefinAccount.count" ] do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "move", target_account_id: target_account.id } }
      }
    end

    assert_equal stale_account.id, entry.reload.account_id
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  test "complete_account_setup does not move a stale account onto a target the admin cannot write" do
    stale_sfa, stale_account = stale_owned_link(account_id: "stale_own_source")
    _target_sfa, target_account = stale_member_link(:read_write, account_id: "active_rw_target", stale: false)
    entry = stale_link_entry(stale_account)

    assert_no_difference [ "Account.count", "SimplefinAccount.count" ] do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "move", target_account_id: target_account.id } }
      }
    end

    assert_equal stale_account.id, entry.reload.account_id
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  test "complete_account_setup moves a stale account the admin owns onto a target shared with full control" do
    stale_sfa, stale_account = stale_owned_link(account_id: "stale_own_move")
    _target_sfa, target_account = stale_member_link(:full_control, account_id: "active_fc_move", stale: false)
    entry = stale_link_entry(stale_account)

    assert_difference [ "Account.count", "SimplefinAccount.count" ], -1 do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "move", target_account_id: target_account.id } }
      }
    end

    assert_equal target_account.id, entry.reload.account_id
  end

  test "setup_accounts offers only writable accounts as stale-move targets" do
    stale_sfa, _stale_account = stale_owned_link(account_id: "stale_own_offer")
    _fc_sfa, fc_target = stale_member_link(:full_control, account_id: "active_fc_offer", stale: false)
    _rw_sfa, rw_target = stale_member_link(:read_write, account_id: "active_rw_offer", stale: false)

    get setup_accounts_simplefin_item_url(@simplefin_item)

    assert_response :success
    target_select = "select[name='stale_account_actions[#{stale_sfa.id}][target_account_id]']"
    assert_select "#{target_select} option[value=?]", fc_target.id, count: 1
    assert_select "#{target_select} option[value=?]", rw_target.id, count: 0
  end

  # complete_account_setup refuses delete and move on a stale account the user
  # may not delete, so the form does not offer them.
  test "setup_accounts offers stale-account actions only on accounts the user may delete" do
    owned_sfa, _ = stale_owned_link(account_id: "stale_own_row")
    full_control_sfa, _ = stale_member_link(:full_control, account_id: "stale_fc_row")
    read_write_sfa, _ = stale_member_link(:read_write, account_id: "stale_rw_row")

    get setup_accounts_simplefin_item_url(@simplefin_item)

    assert_response :success
    assert_select "input[name='stale_account_actions[#{owned_sfa.id}][action]']", minimum: 1
    assert_select "input[name='stale_account_actions[#{full_control_sfa.id}][action]']", count: 0
    assert_select "input[name='stale_account_actions[#{read_write_sfa.id}][action]']", count: 0
  end

  # A stale account the admin may not delete is not offered as a source, but
  # it is still disconnected, so it is no destination for another one either.
  test "setup_accounts does not offer a stale account the admin may not delete as a move target" do
    owned_sfa, _ = stale_owned_link(account_id: "stale_own_dest")
    _fc_sfa, full_control_stale = stale_member_link(:full_control, account_id: "stale_fc_dest")
    _active_sfa, active_target = stale_owned_link(account_id: "active_own_dest", stale: false)

    get setup_accounts_simplefin_item_url(@simplefin_item)

    assert_response :success
    target_select = "select[name='stale_account_actions[#{owned_sfa.id}][target_account_id]']"
    assert_select "#{target_select} option[value=?]", active_target.id, count: 1
    assert_select "#{target_select} option[value=?]", full_control_stale.id, count: 0
  end

  # A relink can move the SimpleFIN account to another holder while the stale
  # action waits for its row lock. The source and its holders are read under
  # that lock, so the action is refused and the new holder keeps the link.
  { "delete" => ->(_target) { { action: "delete" } },
    "move" => ->(target) { { action: "move", target_account_id: target.id } } }.each do |action, action_params|
    test "complete_account_setup does not #{action} a stale account relinked while it waits for the lock" do
      stale_sfa, stale_account = stale_owned_link(account_id: "stale_relinked_#{action}")
      _target_sfa, target_account = stale_owned_link(account_id: "active_relinked_#{action}", stale: false)
      _other_sfa, new_holder = stale_member_link(:read_write, account_id: "new_holder_#{action}")
      entry = stale_link_entry(stale_account)
      SimplefinAccount.any_instance.stubs(:lock!).with do |*|
        Account.where(id: stale_account.id).update_all(simplefin_account_id: nil)
        AccountProvider.find_or_create_by!(provider: stale_sfa) { |link| link.account = new_holder }
        true
      end.returns(true)

      assert_no_difference [ "Account.count", "SimplefinAccount.count" ] do
        post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
          stale_account_actions: { stale_sfa.id => action_params.call(target_account) }
        }
      end

      assert_equal [ new_holder.id ], AccountProvider.where(provider: stale_sfa).pluck(:account_id)
      assert_equal stale_account.id, entry.reload.account_id
      assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
    end
  end

  # Two setup submissions can overlap. The first removes the SimpleFIN account
  # after the second has read it and before the second locks it: that action is
  # skipped, and the ones after it still run.
  test "complete_account_setup skips a stale account removed while it waits for the lock" do
    removed_sfa, removed_account = stale_owned_link(account_id: "stale_removed_first")
    kept_sfa, kept_account = stale_owned_link(account_id: "stale_after_removed")
    removed = false
    remove_after_read = lambda do |*, payload|
      next if removed || !payload[:sql].match?(/FROM "simplefin_accounts" WHERE .*"id" = .* LIMIT/)

      removed = true
      Account.where(id: removed_account.id).update_all(simplefin_account_id: nil)
      SimplefinAccount.where(id: removed_sfa.id).delete_all
    end

    ActiveSupport::Notifications.subscribed(remove_after_read, "sql.active_record") do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { removed_sfa.id => { action: "delete" }, kept_sfa.id => { action: "delete" } }
      }
    end

    assert removed, "the SimpleFIN account is never read"
    assert_redirected_to accounts_path
    assert Account.exists?(removed_account.id)
    refute Account.exists?(kept_account.id)
    refute SimplefinAccount.exists?(kept_sfa.id)
    assert_nil flash[:alert]
  end

  # Write access is read again for each action, under its own lock: here the
  # target's owner lowers the admin's share while the second one waits.
  test "complete_account_setup does not move a stale account onto a target that stopped being writable after an earlier action" do
    first_sfa, _first_account = stale_owned_link(account_id: "stale_first")
    second_sfa, second_account = stale_owned_link(account_id: "stale_second")
    _target_sfa, target = stale_member_link(:full_control, account_id: "active_downgraded", stale: false)
    entry = stale_link_entry(second_account)
    locks = 0
    SimplefinAccount.any_instance.stubs(:lock!).with do |*|
      locks += 1
      AccountShare.where(account: target).update_all(permission: "read_write") if locks == 2
      true
    end.returns(true)

    post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
      stale_account_actions: { first_sfa.id => { action: "delete" }, second_sfa.id => { action: "move", target_account_id: target.id } }
    }

    assert_equal 2, locks
    assert_equal second_account.id, entry.reload.account_id
    assert SimplefinAccount.exists?(second_sfa.id)
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  # Two overlapping submissions must not both create an account for the same
  # SimpleFIN account, so whether it is linked is read under its row lock, and
  # the lock is still held when the account is created.
  test "complete_account_setup creates an account under the SimpleFIN row lock" do
    sfa = @simplefin_item.simplefin_accounts.create!(name: "New", account_id: "sf_setup_locked", currency: "USD",
                                                     account_type: "depository", current_balance: 10)
    connection = ActiveRecord::Base.lease_connection
    test_transaction = connection.current_transaction
    lock_transaction = nil
    steps = []
    watch = lambda do |*, payload|
      case payload[:sql]
      when /FROM "simplefin_accounts" .*FOR UPDATE/
        lock_transaction = connection.current_transaction
        steps << :lock
      when /FROM "accounts" WHERE "accounts"\."simplefin_account_id" =/ then steps << :linked
      when /\AINSERT INTO "accounts"/ then steps << (lock_transaction&.open? ? :create : :create_unlocked)
      when /\AINSERT INTO "account_providers"/ then steps << (lock_transaction&.open? ? :link : :link_unlocked)
      end
    end

    ActiveSupport::Notifications.subscribed(watch, "sql.active_record") do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: { account_types: { sfa.id => "Depository" } }
    end

    assert_equal %i[lock linked create], steps.first(3)
    # Outside it, a relink that waited for the lock would be overwritten here.
    assert_equal :link, steps.last
    refute_same test_transaction, lock_transaction, "the lock is not taken in a transaction of the request"
    assert_equal 1, Account.where(simplefin_account_id: sfa.id).count
    assert_equal sfa.reload.account, sfa.account_provider.account
  end

  # A sync can link the SimpleFIN account without taking the row lock.
  test "complete_account_setup keeps the account it created when its provider link cannot be saved" do
    sfa = @simplefin_item.simplefin_accounts.create!(name: "Raced", account_id: "sf_setup_raced", currency: "USD",
                                                     account_type: "depository", current_balance: 10)
    raced = false
    link_after_check = lambda do |*, payload|
      next if raced || !payload[:sql].match?(/\ASELECT 1 AS one FROM "account_providers" .*"provider_id" =/)

      raced = true
      AccountProvider.insert!({ account_id: accounts(:depository).id, provider_type: "SimplefinAccount", provider_id: sfa.id })
    end

    assert_difference "Account.count", 1 do
      ActiveSupport::Notifications.subscribed(link_after_check, "sql.active_record") do
        post complete_account_setup_simplefin_item_url(@simplefin_item), params: { account_types: { sfa.id => "Depository" } }
      end
    end

    assert raced, "the provider link is never checked"
    assert_redirected_to accounts_path
  end

  test "complete_account_setup creates no account for one linked since the form was opened" do
    linked_sfa = @simplefin_item.simplefin_accounts.create!(name: "linked", account_id: "sf_setup_linked", currency: "USD",
                                                            account_type: "depository", current_balance: 10)
    AccountProvider.create!(account: accounts(:depository), provider: linked_sfa)

    assert_no_difference "Account.count" do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: { account_types: { linked_sfa.id => "Depository" } }
    end

    assert_equal accounts(:depository), linked_sfa.reload.current_account
  end

  test "complete_account_setup skips a new account removed while it waits for the lock" do
    removed_sfa, kept_sfa = %w[removed kept].map do |label|
      @simplefin_item.simplefin_accounts.create!(name: label, account_id: "sf_setup_#{label}", currency: "USD",
                                                 account_type: "depository", current_balance: 10)
    end
    removed = false
    remove_after_read = lambda do |*, payload|
      next if removed || !payload[:sql].match?(/FROM "simplefin_accounts" WHERE .*"id" = .* LIMIT/)

      removed = true
      SimplefinAccount.where(id: removed_sfa.id).delete_all
    end

    assert_difference "Account.count", 1 do
      ActiveSupport::Notifications.subscribed(remove_after_read, "sql.active_record") do
        post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
          account_types: { removed_sfa.id => "Depository", kept_sfa.id => "Depository" }
        }
      end
    end

    assert removed, "the SimpleFIN account is never read"
    assert_redirected_to accounts_path
    assert_equal 1, Account.where(simplefin_account_id: kept_sfa.id).count
  end

  # The row lock is held until the SimpleFIN account is gone, so no relink can
  # land between the check and the delete: the transaction that took the lock
  # is the request's own, and it is still open when the account is destroyed.
  test "complete_account_setup deletes a stale account before releasing the SimpleFIN row lock" do
    stale_sfa, _stale_account = stale_owned_link(account_id: "stale_lock_held")
    connection = ActiveRecord::Base.lease_connection
    test_transaction = connection.current_transaction
    lock_transaction = nil
    lock_binds = nil
    lock_open_at_destroy = nil
    note_lock = lambda do |*, payload|
      next if lock_transaction || !payload[:sql].match?(/FROM "simplefin_accounts" .*FOR UPDATE/)

      lock_transaction = connection.current_transaction
      binds = payload[:type_casted_binds]
      lock_binds = Array(binds.respond_to?(:call) ? binds.call : binds).map(&:to_s)
    end
    Account.any_instance.stubs(:destroy!).with do |*|
      lock_open_at_destroy = lock_transaction&.open?
      true
    end.returns(true)

    ActiveSupport::Notifications.subscribed(note_lock, "sql.active_record") do
      post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
        stale_account_actions: { stale_sfa.id => { action: "delete" } }
      }
    end

    assert lock_transaction, "the SimpleFIN account row is never locked"
    assert_includes lock_binds, stale_sfa.id
    refute_same test_transaction, lock_transaction, "the lock is not taken in a transaction of the request"
    assert lock_open_at_destroy, "the lock's transaction is closed before the account is destroyed"
    assert_not SimplefinAccount.exists?(stale_sfa.id)
  end

  # complete_account_setup takes the actions in the order submitted. Entries
  # moved into another stale account would go when that one is deleted.
  test "complete_account_setup does not move a stale account's entries into another stale account" do
    first_sfa, first_account = stale_owned_link(account_id: "stale_move_first")
    second_sfa, second_account = stale_owned_link(account_id: "stale_move_second")
    entry = stale_link_entry(first_account)

    post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
      stale_account_actions: {
        first_sfa.id => { action: "move", target_account_id: second_account.id },
        second_sfa.id => { action: "delete" }
      }
    }

    assert Entry.exists?(entry.id), "the moved entry was deleted with the second stale account"
    assert_equal first_account.id, entry.reload.account_id
    assert_not Account.exists?(second_account.id)
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  # The target's sync is queued once the move commits. If the queue is down then,
  # the move stands, and the other actions still run.
  test "complete_account_setup carries on when the sync after a move cannot be queued" do
    first_sfa, first_account = stale_owned_link(account_id: "stale_move_queue")
    second_sfa, second_account = stale_owned_link(account_id: "stale_delete_after")
    target_sfa, target_account = stale_owned_link(account_id: "move_target_queue", stale: false)
    target_sfa.ensure_account_provider!
    entry = stale_link_entry(first_account)
    SyncJob.queue_adapter.expects(:enqueue).once.raises(RedisClient::CannotConnectError, "Connection refused")

    post complete_account_setup_simplefin_item_url(@simplefin_item), params: {
      stale_account_actions: {
        first_sfa.id => { action: "move", target_account_id: target_account.id },
        second_sfa.id => { action: "delete" }
      }
    }

    assert_redirected_to accounts_path
    assert_equal target_account.id, entry.reload.account_id
    assert_not Account.exists?(first_account.id)
    assert_not Account.exists?(second_account.id), "the action after the move did not run"
    assert_equal I18n.t("simplefin_items.complete_account_setup.stale_accounts_errors", count: 1), flash[:alert]
  end

  test "complete_account_setup's stream lists only the manual accounts the viewer can access" do
    own, shared, private_account = create_manual_accounts_for_scope_test

    post complete_account_setup_simplefin_item_url(@simplefin_item),
         params: { sync_start_date: Date.today.to_s },
         headers: { "Turbo-Frame" => "modal" }

    assert_turbo_stream action: "update", target: "manual-accounts"
    assert_includes response.body, own.name
    assert_includes response.body, shared.name
    assert_not_includes response.body, private_account.name
  end

  private
    # An account linked through AccountProvider to an old SimpleFIN account,
    # and a new SimpleFIN account to relink it to.
    def simplefin_replacement_link(label)
      account = Account.create!(family: @family, owner: users(:family_admin), name: "Citi #{label}", balance: 0,
                                currency: "USD", accountable: CreditCard.create!(subtype: "credit_card"))
      sfa_old = @simplefin_item.simplefin_accounts.create!(name: "Citi Card-OLD", account_id: "sf_#{label}_old", currency: "USD",
                                                           account_type: "credit", current_balance: 0)
      sfa_new = @simplefin_item.simplefin_accounts.create!(name: "Citi Card-NEW", account_id: "sf_#{label}_new", currency: "USD",
                                                           account_type: "credit", current_balance: -100)
      AccountProvider.create!(account: account, provider: sfa_old)
      [ account, sfa_old, sfa_new ]
    end

    # Runs `change` once, right after the request first reads the account's
    # SimpleFIN links: another relink committing at that moment, without threads.
    def after_first_link_read_of(account, change)
      changed = false
      watch = lambda do |*, payload|
        next if changed
        next unless payload[:sql].match?(/FROM "account_providers" WHERE "account_providers"\."account_id" = \$1 AND "account_providers"\."provider_type" = \$2/)
        binds = payload[:type_casted_binds]
        binds = binds.call if binds.respond_to?(:call)
        next unless Array(binds).first.to_s == account.id

        changed = true
        change.call
      end
      ActiveSupport::Notifications.subscribed(watch, "sql.active_record") { yield }
      assert changed, "the account's SimpleFIN links were never read"
    end

    # A SimpleFIN account linked (legacy FK) to an account family_member owns
    # and family_admin holds exactly `permission` on. It reads as stale unless
    # `stale: false` lists it upstream (#upstream_accounts!).
    def stale_member_link(permission, account_id:, stale: true)
      account = @family.accounts.create!(owner: users(:family_member), name: account_id, balance: 0, currency: "USD",
                                         accountable: Depository.create!(subtype: "checking"))
      account.account_shares.where(user: users(:family_admin)).destroy_all
      account.share_with!(users(:family_admin), permission: permission)
      assert_equal permission, account.reload.permission_for(users(:family_admin))
      simplefin_link(account, account_id, stale)
    end

    # As #stale_member_link, for an account family_admin owns.
    def stale_owned_link(account_id:, stale: true)
      account = @family.accounts.create!(owner: users(:family_admin), name: account_id, balance: 0, currency: "USD",
                                         accountable: Depository.create!(subtype: "checking"))
      simplefin_link(account, account_id, stale)
    end

    def simplefin_link(account, account_id, stale)
      sfa = @simplefin_item.simplefin_accounts.create!(name: account_id, account_id: account_id, currency: "USD",
                                                       current_balance: 0, account_type: "depository")
      sfa.update!(account: account)
      account.update!(simplefin_account_id: sfa.id)
      upstream_accounts!(account_id) unless stale
      upstream_accounts!
      [ sfa, account ]
    end

    # The last sync's upstream list: a SimpleFIN account missing from it is
    # stale, and an empty list makes none stale, so it always holds one
    # account no test links.
    def upstream_accounts!(*account_ids)
      @upstream_account_ids = ((@upstream_account_ids || [ "still_upstream" ]) + account_ids).uniq
      @simplefin_item.update!(raw_payload: { accounts: @upstream_account_ids.map { |id| { id: id } } })
    end

    def stale_link_entry(account)
      Entry.create!(account: account, name: "Stale entry", amount: 25, currency: "USD", date: Date.current,
                    entryable: Transaction.create!)
    end

    # The #manual-accounts list rebuilt in this response must match /accounts
    # for the viewer: their own manual accounts and those shared with them,
    # never a member's account that was not shared.
    def create_manual_accounts_for_scope_test
      admin = users(:family_admin)
      member = users(:family_member)
      build = ->(name, owner) {
        Account.create!(family: families(:dylan_family), owner: owner, name: name, currency: "USD", balance: 0,
                        accountable: Depository.create!(subtype: "checking"))
      }
      own = build.call("Admin Own Manual Marker", admin)
      shared = build.call("Member Shared Manual Marker", member)
      shared.account_shares.create!(user: admin, permission: "read_only")
      private_account = build.call("Member Private Manual Marker", member)
      [ own, shared, private_account ]
    end
end
