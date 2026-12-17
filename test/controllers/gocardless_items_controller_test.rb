require "test_helper"

class GocardlessItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
    @item = @family.gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-1")
  end

  test "bank picker renders the modal and institutions" do
    Provider::Gocardless.any_instance.stubs(:get_institutions).returns([ { id: "TEST_BANK", name: "Test bank", transaction_total_days: 730 } ])
    get new_gocardless_item_url, headers: { "Turbo-Frame" => "modal" }
    assert_response :success
    assert_select "turbo-frame#modal"
    assert_select "button", text: /Test bank/
  end

  test "members cannot create connections" do
    sign_in users(:family_member)
    assert_no_difference "GocardlessItem.count" do
      post gocardless_items_url, params: { gocardless_item: { secret_id: "id", secret_key: "key" } }, as: :json
    end
    assert_response :forbidden
  end

  test "blank secrets keep stored credentials and updates reach other connections" do
    other = @family.gocardless_items.create!(name: "Second bank", secret_id: "old-id", secret_key: "old-key")
    patch gocardless_item_url(@item), params: { gocardless_item: { secret_id: "", secret_key: "" } }
    assert_equal "test-id", @item.reload.secret_id

    patch gocardless_item_url(@item), params: { gocardless_item: { secret_id: "new-id", secret_key: "new-key" } }
    assert_equal "new-id", other.reload.secret_id
    assert_equal "new-key", other.secret_key
  end

  test "setup form creates accounts from the submitted per-account types" do
    depository = @item.gocardless_accounts.create!(name: "Current", currency: "GBP", gocardless_account_id: "acc-1", current_balance: 10)
    skipped = @item.gocardless_accounts.create!(name: "Savings", currency: "GBP", gocardless_account_id: "acc-2", current_balance: 20)

    assert_difference -> { @family.accounts.count }, 1 do
      post complete_account_setup_gocardless_item_url(@item), params: {
        account_types: {
          depository.id => "Depository",
          skipped.id => "skip"
        }
      }
    end

    assert_redirected_to accounts_url
    assert depository.reload.account_provider.present?
    assert skipped.reload.account_provider.blank?
  end

  test "setup form reports failure rather than success when account creation raises" do
    account = @item.gocardless_accounts.create!(name: "Current", currency: "GBP", gocardless_account_id: "acc-1")
    Account.stubs(:create_and_sync).raises(StandardError, "boom")

    assert_no_difference -> { @family.accounts.count } do
      post complete_account_setup_gocardless_item_url(@item), params: { account_types: { account.id => "Depository" } }
    end

    assert_redirected_to accounts_url
    assert_equal I18n.t("gocardless_items.complete_account_setup.creation_failed_count", count: 1), flash[:alert]
    assert_nil account.reload.account_provider
  end

  test "setup form renders one type select per unlinked account" do
    account = @item.gocardless_accounts.create!(name: "Current", currency: "GBP", gocardless_account_id: "acc-1")

    get setup_accounts_gocardless_item_url(@item)

    assert_response :success
    assert_select "input[name='account_types[#{account.id}]']"
  end

  test "cannot access another family's connection" do
    other = families(:empty).gocardless_items.create!(name: "Other bank", secret_id: "id", secret_key: "key")
    patch gocardless_item_url(other), params: { gocardless_item: { name: "Changed" } }
    assert_response :not_found
    assert_equal "Other bank", other.reload.name
  end

  test "a first connection completes in the session that started it" do
    @item.update!(requisition_id: nil)
    stub_new_consent
    reference = start_connection(requisition_id: "requisition-new")
    assert_not_equal @item.id, reference, "the reference is random, not the item id"
    assert_equal 730, @item.reload.max_historical_days

    Provider::Gocardless.any_instance.stubs(:get_requisition).with(requisition_id: "requisition-new").returns(status: "LN", accounts: [ "account-1" ])
    GocardlessItem.any_instance.expects(:sync_later).once
    get callback_gocardless_items_url(ref: reference)

    assert_redirected_to accounts_url
    assert_equal "LN", @item.reload.requisition_status
    assert @item.pending_account_setup?
  end

  test "a first-connection reference from another session does nothing" do
    @item.update!(requisition_id: nil)
    stub_new_consent
    reference = start_connection(requisition_id: "requisition-new")

    reset!
    sign_in users(:family_admin)
    Provider::Gocardless.any_instance.expects(:get_requisition).never
    get callback_gocardless_items_url(ref: reference)

    assert_redirected_to accounts_url
    assert_equal I18n.t("gocardless_items.callback.unknown_connection"), flash[:alert]
  end

  test "the item id is no longer accepted as a callback reference" do
    Provider::Gocardless.any_instance.expects(:get_requisition).never
    get callback_gocardless_items_url(ref: @item.id)
    assert_redirected_to accounts_url
    assert_nil @item.reload.requisition_status
  end

  test "an abandoned first connection leaves no live connection, and connecting again reuses the item" do
    @item.update!(requisition_id: nil)
    stub_new_consent
    reference = start_connection(requisition_id: "requisition-new")

    Provider::Gocardless.any_instance.stubs(:get_requisition).with(requisition_id: "requisition-new").returns(status: "RJ", accounts: [])
    Provider::Gocardless.any_instance.expects(:delete_requisition).with(requisition_id: "requisition-new")
    get callback_gocardless_items_url(ref: reference)

    assert_nil @item.reload.requisition_id
    assert_not GocardlessItem.syncable.exists?(@item.id)

    assert_no_difference "GocardlessItem.count" do
      start_connection(requisition_id: "requisition-again")
    end
    assert_equal "requisition-again", @item.reload.requisition_id
  end

  test "a consent abandoned before the callback is hidden, unsynced and reused" do
    @item.update!(requisition_id: "requisition-stale", requisition_status: "CR")
    assert_not GocardlessItem.syncable.exists?(@item.id)
    stub_new_consent
    Provider::Gocardless.any_instance.expects(:delete_requisition).with(requisition_id: "requisition-stale")

    assert_no_difference "GocardlessItem.count" do
      start_connection(requisition_id: "requisition-again")
    end
    assert_equal "requisition-again", @item.reload.requisition_id
  end

  test "connect shows a translated message, not the raw API error" do
    Provider::Gocardless.any_instance.stubs(:get_institution).raises(Provider::Gocardless::GocardlessError.new("Raw upstream body", :fetch_failed))
    assert_difference -> { DebugLogEntry.where(provider_key: "gocardless").count }, 1 do
      post connect_gocardless_items_url, params: { institution_id: "TEST_BANK" }
    end
    assert_redirected_to new_gocardless_item_url
    assert_equal I18n.t("gocardless_items.errors.unexpected"), flash[:alert]
  end

  test "consent redirects require HTTPS and a trusted host" do
    controller = GocardlessItemsController.new
    assert controller.send(:valid_gocardless_redirect_url?, "https://bankaccountdata.gocardless.com/consent")
    assert_not controller.send(:valid_gocardless_redirect_url?, "http://bankaccountdata.gocardless.com/consent")
    assert_not controller.send(:valid_gocardless_redirect_url?, "https://gocardless.com.attacker.example/consent")
  end
  test "a member sees only shared accounts on a GoCardless card" do
    shared, private_account = [ "Shared GoCardless account", "Private GoCardless account" ].map.with_index do |name, index|
      account = @family.accounts.create!(name: name, balance: 10, currency: "GBP", accountable: Depository.new, owner: users(:family_admin))
      account.account_shares.destroy_all
      row = @item.gocardless_accounts.create!(name: name, currency: "GBP", gocardless_account_id: "account-#{index}")
      row.ensure_account_provider!(account)
      account
    end
    shared.account_shares.create!(user: users(:family_member), permission: "read_only")
    sign_in users(:family_member)

    get accounts_url

    assert_response :success
    assert_includes response.body, shared.name
    assert_not_includes response.body, private_account.name
  end

  test "bank sync settings include configured GoCardless in your connections" do
    get settings_providers_url
    assert_response :success
    assert_select "details#gocardless-connection summary h3", text: "GoCardless"
    assert_select "div#gocardless-providers-panel", count: 1
  end

  test "bank sync settings offer GoCardless when unconfigured" do
    @item.destroy!
    get settings_providers_url
    assert_response :success
    assert_select "details#gocardless-connection", count: 0
    assert_select "a[href=?]", connect_form_settings_providers_path(provider_key: "gocardless")
  end

  test "reconnect renews consent and swaps the requisition on callback" do
    @item.update!(institution_id: "TEST_BANK", institution_name: "Test bank", status: :requires_update)
    stub_new_consent
    reference = nil
    Provider::Gocardless.any_instance.expects(:create_requisition).with { |args| reference = args[:reference] }
                        .returns(id: "requisition-2", status: "CR", link: "https://bankaccountdata.gocardless.com/psd2/start/x")

    post reauthorize_gocardless_item_url(@item)
    assert_redirected_to "https://bankaccountdata.gocardless.com/psd2/start/x"
    assert_not_equal @item.id, reference

    Provider::Gocardless.any_instance.stubs(:get_requisition).with(requisition_id: "requisition-2").returns(status: "LN", accounts: [ "account-1" ])
    Provider::Gocardless.any_instance.expects(:delete_requisition).with(requisition_id: "requisition-1")
    GocardlessItem.any_instance.expects(:sync_later).once

    get callback_gocardless_items_url(ref: reference)

    @item.reload
    assert_redirected_to accounts_path
    assert_equal "requisition-2", @item.requisition_id
    assert @item.good?
    assert_in_delta 730.days.from_now, @item.consent_expires_at, 1.minute
  end

  test "an abandoned reconnect keeps the current requisition" do
    @item.update!(institution_id: "TEST_BANK")
    stub_new_consent
    reference = nil
    Provider::Gocardless.any_instance.stubs(:create_requisition).with { |args| reference = args[:reference] }
                        .returns(id: "requisition-2", status: "CR", link: "https://bankaccountdata.gocardless.com/psd2/start/x")
    post reauthorize_gocardless_item_url(@item)

    Provider::Gocardless.any_instance.stubs(:get_requisition).with(requisition_id: "requisition-2").returns(status: "RJ", accounts: [])
    Provider::Gocardless.any_instance.expects(:delete_requisition).with(requisition_id: "requisition-2")
    get callback_gocardless_items_url(ref: reference)

    assert_equal "requisition-1", @item.reload.requisition_id
  end

  test "a reconnect reference only completes in the session that started it" do
    @item.update!(institution_id: "TEST_BANK")
    stub_new_consent
    reference = nil
    Provider::Gocardless.any_instance.stubs(:create_requisition).with { |args| reference = args[:reference] }
                        .returns(id: "requisition-2", status: "CR", link: "https://bankaccountdata.gocardless.com/psd2/start/x")
    post reauthorize_gocardless_item_url(@item)

    reset!
    sign_in users(:family_admin)
    Provider::Gocardless.any_instance.expects(:get_requisition).never

    get callback_gocardless_items_url(ref: reference)

    assert_redirected_to accounts_path
    assert_equal "requisition-1", @item.reload.requisition_id
  end

  test "deleting a connection revokes its requisition" do
    Provider::Gocardless.any_instance.expects(:delete_requisition).with(requisition_id: "requisition-1")
    delete gocardless_item_url(@item)
    assert @item.reload.scheduled_for_deletion?
  end

  test "existing account picker lets users choose among bank connections" do
    other = @family.gocardless_items.create!(name: "Second bank", secret_id: "id", secret_key: "key", requisition_id: "req-2")
    row = other.gocardless_accounts.create!(name: "Second current", currency: "GBP", account_id: "upstream-2", account_type: "CACC")
    account = @family.accounts.create!(name: "Manual", balance: 0, currency: "GBP", accountable: Depository.new)

    get select_existing_account_gocardless_items_url(account_id: account.id), headers: { "Turbo-Frame" => "modal" }
    assert_response :success
    assert_select "turbo-frame#modal"
    assert_select "a[href=?]", select_existing_account_gocardless_items_path(account_id: account.id, gocardless_item_id: other.id)

    get select_existing_account_gocardless_items_url(account_id: account.id, gocardless_item_id: other.id)
    assert_response :success
    assert_select "input[name='gocardless_account_id'][value='upstream-2']"
    assert_select "input[name='gocardless_item_id'][value=?]", other.id

    post link_existing_account_gocardless_items_url, params: { account_id: account.id, gocardless_item_id: other.id, gocardless_account_id: "upstream-2" }
    assert_redirected_to accounts_url
    assert_equal account, row.reload.account
  end

  test "deleting a connection unlinks but retains financial accounts" do
    account = @family.accounts.create!(name: "Keep me", balance: 42, currency: "GBP", accountable: Depository.new)
    row = @item.gocardless_accounts.create!(name: "Current", currency: "GBP", account_id: "upstream")
    row.ensure_account_provider!(account)
    Provider::Gocardless.any_instance.stubs(:delete_requisition)

    assert_no_difference "Account.count" do
      delete gocardless_item_url(@item)
    end
    assert_nil row.reload.account_provider
    assert_equal 42, account.reload.balance
  end

  test "credential forms never render stored secrets" do
    get connect_form_settings_providers_url(provider_key: "gocardless")
    assert_response :success
    assert_select "input[type=password][value='test-key']", count: 0
    assert_select "input[type=password][value='test-id']", count: 0
  end

  test "reconnect notice stays inside the replaceable connection card" do
    @item.update!(institution_id: "TEST_BANK", consent_expires_at: 1.day.from_now)
    get accounts_url
    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@item)} form[action=?]", reauthorize_gocardless_item_path(@item), count: 1
  end

  test "admin authorization runs before the inherited connection lookup" do
    sign_in users(:family_member)
    GocardlessItemsController.any_instance.expects(:set_item).never
    patch gocardless_item_url(@item), params: { gocardless_item: { name: "Changed" } }, as: :json
    assert_response :forbidden
    assert_equal "Test bank", @item.reload.name
  end

  private

    def stub_new_consent
      Provider::Gocardless.any_instance.stubs(:get_institution).returns(id: "TEST_BANK", name: "Test bank", transaction_total_days: "730", max_access_valid_for_days: "730")
      Provider::Gocardless.any_instance.stubs(:create_agreement).returns(id: "agreement-2", access_valid_for_days: 730, max_historical_days: 730)
    end

    def start_connection(requisition_id:)
      reference = nil
      Provider::Gocardless.any_instance.stubs(:create_requisition).with { |args| reference = args[:reference] }
                          .returns(id: requisition_id, status: "CR", link: "https://bankaccountdata.gocardless.com/psd2/start/x")
      post connect_gocardless_items_url, params: { institution_id: "TEST_BANK" }
      assert_redirected_to "https://bankaccountdata.gocardless.com/psd2/start/x"
      reference
    end
end
