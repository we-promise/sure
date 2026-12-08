require "test_helper"

# Mercury preloads, offers and links accounts as the provider kit does.
class MercuryItemsSelectionTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
    @item = mercury_items(:one)
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
  end

  teardown do
    Rails.cache = @original_cache
  end

  test "preloading with an unknown connection id asks which connection to use" do
    get preload_accounts_mercury_items_url(mercury_item_id: SecureRandom.uuid), as: :json

    assert_equal [ "select_connection", I18n.t("mercury_items.select_accounts.select_connection") ],
                 response.parsed_body.values_at("error", "error_message")
  end

  test "an unexpected preload error reports a translated message, not the raw one" do
    MercuryItem.any_instance.stubs(:mercury_provider).raises(StandardError, "raw internal detail")

    get preload_accounts_mercury_items_url, as: :json

    assert_equal [ "unexpected_error", I18n.t("mercury_items.errors.unexpected_error") ],
                 response.parsed_body.values_at("error", "error_message")
  end

  test "a cached empty account list is served from the cache" do
    Rails.cache.write(MercuryItem::AccountFlow.cache_key(@family, @item), [])
    Provider::Mercury.any_instance.expects(:get_accounts).never

    get preload_accounts_mercury_items_url, as: :json

    assert_equal({ "success" => true, "has_accounts" => false, "cached" => true }, response.parsed_body)
  end

  test "an account type Mercury does not support offers nothing" do
    stub_accounts([ { id: "acc_1", name: "Checking" } ])

    get select_accounts_mercury_items_url(accountable_type: "Loan")

    assert_redirected_to new_account_path
    assert_equal I18n.t("mercury_items.select_accounts.no_accounts_found"), flash[:alert]
  end

  test "an unknown existing account redirects instead of a 404" do
    get select_existing_account_mercury_items_url(account_id: SecureRandom.uuid)

    assert_redirected_to accounts_path
    assert_equal I18n.t("mercury_items.select_existing_account.no_account_specified"), flash[:alert]
  end

  test "an empty account list for an existing account says no accounts were found" do
    stub_accounts([])

    get select_existing_account_mercury_items_url(account_id: accounts(:depository).id)

    assert_redirected_to accounts_path
    assert_equal I18n.t("mercury_items.select_accounts.no_accounts_found"), flash[:alert]
  end

  test "an existing account sees the already-linked message when all compatible accounts are linked" do
    checking = mercury_accounts(:checking_account)
    AccountProvider.create!(provider: checking, account: accounts(:depository))
    stub_accounts([ { id: checking.account_id, type: "checking" }, { id: "card", kind: "credit" } ])
    manual = @family.accounts.create!(name: "Checking", balance: 0, currency: "USD", accountable: Depository.new)

    get select_existing_account_mercury_items_url(account_id: manual.id)

    assert_redirected_to accounts_path
    assert_equal I18n.t("mercury_items.select_existing_account.all_accounts_already_linked"), flash[:alert]
  end

  test "a new credit card cannot be linked to an upstream checking account" do
    stub_accounts([ { id: "checking", name: "Checking", type: "checking" } ])

    assert_no_difference [ "Account.count", "AccountProvider.count" ] do
      post link_accounts_mercury_items_url, params: { account_ids: [ "checking" ], accountable_type: "CreditCard" }
    end

    assert_redirected_to new_account_path
  end

  test "linking an account type Mercury does not support is refused" do
    assert_no_difference "Account.count" do
      post link_accounts_mercury_items_url, params: { account_ids: [ "acc_1" ], accountable_type: "Loan" }
    end

    assert_redirected_to new_account_path
    assert_equal I18n.t("mercury_items.link_accounts.invalid_account_type"), flash[:alert]
  end

  test "linking when the provider lists no accounts fails cleanly" do
    stub_accounts(nil)

    post link_accounts_mercury_items_url, params: { account_ids: [ "acc_1" ], accountable_type: "Depository" }

    assert_redirected_to new_account_path
    assert_equal I18n.t("mercury_items.link_accounts.link_failed"), flash[:alert]
  end

  test "linking rejects a cached account that the provider no longer lists" do
    Rails.cache.write(MercuryItem::AccountFlow.cache_key(@family, @item), [ { id: "acc_cached", name: "Cached" } ])
    Provider::Mercury.any_instance.expects(:get_accounts).returns(accounts: [])

    assert_no_difference "AccountProvider.count" do
      post link_accounts_mercury_items_url, params: { account_ids: [ "acc_cached" ], accountable_type: "Depository" }
    end
  end

  test "both existing-account actions require owner or full control access" do
    account = accounts(:depository)
    account.update!(owner: users(:family_member))
    account.account_shares.where(user: users(:family_admin)).delete_all
    share = account.account_shares.create!(user: users(:family_admin), permission: :read_only)
    Provider::Mercury.any_instance.expects(:get_accounts).never

    [ share, nil ].each do |current_share|
      share.destroy! unless current_share
      get select_existing_account_mercury_items_url(account_id: account.id)
      assert_redirected_to accounts_path
      assert_no_difference "AccountProvider.count" do
        post link_existing_account_mercury_items_url, params: { account_id: account.id, mercury_account_id: "acc_1" }
      end
      assert_redirected_to accounts_path
    end
  end

  test "linking an unknown existing account redirects instead of a 404" do
    post link_existing_account_mercury_items_url, params: { account_id: SecureRandom.uuid, mercury_account_id: "acc_1" }

    assert_redirected_to accounts_path
    assert_equal "No account specified", flash[:alert]
  end

  test "linking an existing account to a provider account the list lacks says it was not found" do
    stub_accounts([ { id: "acc_1", name: "Checking" } ])

    post link_existing_account_mercury_items_url, params: { account_id: accounts(:depository).id, mercury_account_id: "acc_missing" }

    assert_redirected_to accounts_path
    assert_equal "Mercury account not found", flash[:alert]
  end

  test "choosing a Mercury account for an existing account of an unsupported type says so" do
    stub_accounts([ { id: "acc_1", name: "Checking" } ])

    get select_existing_account_mercury_items_url(account_id: accounts(:loan).id)

    assert_redirected_to accounts_path
    assert_equal I18n.t("mercury_items.link_accounts.invalid_account_type"), flash[:alert]
  end

  test "linking an existing account of a type Mercury does not support is refused" do
    stub_accounts([ { id: "acc_1", name: "Checking" } ])

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_mercury_items_url, params: { account_id: accounts(:loan).id, mercury_account_id: "acc_1" }
    end

    assert_redirected_to accounts_path
    assert_equal I18n.t("mercury_items.link_accounts.invalid_account_type"), flash[:alert]
  end

  test "linking an existing account links it once and refuses a second link either way" do
    stub_accounts([ { id: "acc_1", name: "Checking" }, { id: "acc_2", name: "Savings" } ])
    MercuryItem.any_instance.expects(:sync_later).once
    other = @family.accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Depository.new)

    assert_difference "AccountProvider.count", 1 do
      post link_existing_account_mercury_items_url, params: { account_id: accounts(:depository).id, mercury_account_id: "acc_1" }
    end
    assert_equal I18n.t("mercury_items.link_existing_account.success", account_name: accounts(:depository).name), flash[:notice]
    assert_equal accounts(:depository), @item.mercury_accounts.find_by!(account_id: "acc_1").account_provider.account

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_mercury_items_url, params: { account_id: accounts(:depository).id, mercury_account_id: "acc_2" }
    end
    assert_equal I18n.t("mercury_items.link_existing_account.account_already_linked"), flash[:alert]

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_mercury_items_url, params: { account_id: other.id, mercury_account_id: "acc_1" }
    end
    assert_equal I18n.t("mercury_items.link_existing_account.provider_account_already_linked"), flash[:alert]
  end

  test "a connection whose token is blank doesn't count as a second connection" do
    MercuryItem.create!(family: @family, name: "Blanked", token: "temporary").update_column(:token, " ")
    stub_accounts([ { id: "acc_1", name: "Checking" } ])

    get select_accounts_mercury_items_url(accountable_type: "Depository")

    assert_response :success
    assert_includes response.body, "Checking"
  end

  private
    def stub_accounts(accounts)
      Provider::Mercury.any_instance.stubs(:get_accounts).returns(accounts: accounts)
    end
end
