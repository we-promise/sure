# frozen_string_literal: true

require "test_helper"

class MercuryItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    Rails.cache.clear
    SyncJob.stubs(:perform_later)

    @family = families(:dylan_family)
    @existing_item = mercury_items(:one)
    @second_item = MercuryItem.create!(
      family: @family,
      name: "Business Mercury",
      token: "second_mercury_token",
      base_url: "https://api.mercury.com/api/v1"
    )
  end

  teardown do
    Rails.cache.clear
  end

  test "create adds a new mercury connection without overwriting existing credentials" do
    existing_token = @existing_item.token

    assert_difference "MercuryItem.count", 1 do
      post mercury_items_url, params: {
        mercury_item: {
          name: "Joint Mercury",
          token: "joint_mercury_token",
          base_url: "https://api.mercury.com/api/v1"
        }
      }
    end

    assert_redirected_to accounts_path
    assert_equal existing_token, @existing_item.reload.token
    assert_equal "joint_mercury_token", @family.mercury_items.find_by!(name: "Joint Mercury").token
  end

  test "update changes only the selected mercury connection" do
    existing_token = @existing_item.token

    patch mercury_item_url(@second_item), params: {
      mercury_item: {
        name: "Renamed Business Mercury",
        token: "updated_second_token",
        base_url: "https://api-sandbox.mercury.com/api/v1"
      }
    }

    assert_redirected_to accounts_path
    assert_equal existing_token, @existing_item.reload.token
    assert_equal "Renamed Business Mercury", @second_item.reload.name
    assert_equal "updated_second_token", @second_item.token
    assert_equal "https://api-sandbox.mercury.com/api/v1", @second_item.base_url
  end

  test "invalid create outside a frame redirects instead of rendering a missing template" do
    assert_no_difference "MercuryItem.count" do
      post mercury_items_url, params: { mercury_item: { name: "Joint Mercury", token: "" } }
    end

    assert_response :see_other
    assert_redirected_to settings_providers_path
    assert_match "Token can't be blank", flash[:alert]
  end

  test "invalid create from the page shows the error in the panel" do
    post mercury_items_url,
         params: { mercury_item: { name: "Joint Mercury", token: "" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "mercury-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("Token can't be blank")
  end

  test "invalid update outside a frame redirects instead of rendering a missing template" do
    patch mercury_item_url(@second_item), params: { mercury_item: { name: "" } }

    assert_response :see_other
    assert_redirected_to settings_providers_path
    assert_match "Name can't be blank", flash[:alert]
    assert_equal "Business Mercury", @second_item.reload.name
  end

  # Connection rows post from the page, so Turbo asks for a stream without a Turbo-Frame header.
  test "update from the page re-renders the panel in place instead of leaving for accounts" do
    patch mercury_item_url(@second_item),
          params: { mercury_item: { name: "Renamed Business Mercury" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "mercury-providers-panel"
    assert_includes response.body, %(id="mercury-providers-panel")
    assert_equal "Renamed Business Mercury", @second_item.reload.name
  end

  test "invalid update from the page re-renders the panel with the error" do
    patch mercury_item_url(@second_item),
          params: { mercury_item: { name: "" } },
          as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "mercury-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("Name can't be blank")
  end

  # Redirecting back to Bank sync would collapse the open connection row.
  test "sync from the panel re-renders the panel in place" do
    post sync_mercury_item_url(@second_item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: "mercury-providers-panel"
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert @second_item.reload.syncing?
  end

  test "blank token update preserves the selected mercury token" do
    original_token = @second_item.token

    patch mercury_item_url(@second_item), params: {
      mercury_item: {
        name: "Renamed Business Mercury",
        token: "",
        base_url: "https://api.mercury.com/api/v1"
      }
    }

    assert_redirected_to accounts_path
    assert_equal "Renamed Business Mercury", @second_item.reload.name
    assert_equal original_token, @second_item.token
  end

  test "update expires selected mercury account cache when credentials change" do
    Rails.cache.expects(:delete).with(mercury_cache_key(@existing_item)).never
    Rails.cache.expects(:delete).with(mercury_cache_key(@second_item)).once

    patch mercury_item_url(@second_item), params: {
      mercury_item: {
        name: "Renamed Business Mercury",
        token: "updated_second_token",
        base_url: "https://api-sandbox.mercury.com/api/v1"
      }
    }

    assert_redirected_to accounts_path
  end

  test "update expires selected mercury account cache when only the base URL changes" do
    Rails.cache.expects(:delete).with(mercury_cache_key(@existing_item)).never
    Rails.cache.expects(:delete).with(mercury_cache_key(@second_item)).once

    patch mercury_item_url(@second_item), params: {
      mercury_item: { base_url: "https://api.mercury.com/api/v1" }
    }

    assert_redirected_to accounts_path
  end

  test "update does not expire selected mercury account cache for name-only changes" do
    Rails.cache.expects(:delete).never

    patch mercury_item_url(@second_item), params: {
      mercury_item: {
        name: "Renamed Business Mercury"
      }
    }

    assert_redirected_to accounts_path
    assert_equal "Renamed Business Mercury", @second_item.reload.name
  end

  test "preload accounts uses selected mercury item cache key" do
    Rails.cache.expects(:read).with(mercury_cache_key(@second_item)).returns(nil)
    Rails.cache.expects(:write).with(mercury_cache_key(@second_item), mercury_accounts_payload, expires_in: 5.minutes)

    provider = mock("mercury_provider")
    provider.expects(:get_accounts).returns(accounts: mercury_accounts_payload)
    Provider::Mercury.expects(:new)
      .with(@second_item.token, base_url: @second_item.effective_base_url)
      .returns(provider)

    get preload_accounts_mercury_items_url, params: { mercury_item_id: @second_item.id }, as: :json

    assert_response :success
    response = JSON.parse(@response.body)
    assert_equal true, response["success"]
    assert_equal true, response["has_accounts"]
  end

  test "select accounts requires an explicit connection when multiple mercury items exist" do
    get select_accounts_mercury_items_url, params: { accountable_type: "Depository" }

    assert_redirected_to settings_providers_path
    assert_equal "Choose a Mercury connection in Provider Settings.", flash[:alert]
  end

  test "select accounts renders the selected mercury item id" do
    Rails.cache.expects(:read).with(mercury_cache_key(@second_item)).returns(nil)
    Rails.cache.expects(:write).with(mercury_cache_key(@second_item), mercury_accounts_payload, expires_in: 5.minutes)

    provider = mock("mercury_provider")
    provider.expects(:get_accounts).returns(accounts: mercury_accounts_payload)
    Provider::Mercury.expects(:new)
      .with(@second_item.token, base_url: @second_item.effective_base_url)
      .returns(provider)

    get select_accounts_mercury_items_url, params: {
      mercury_item_id: @second_item.id,
      accountable_type: "Depository"
    }

    assert_response :success
    assert_includes @response.body, %(name="mercury_item_id")
    assert_includes @response.body, %(value="#{@second_item.id}")
  end

  test "select existing account renders the selected mercury item id" do
    account = @family.accounts.create!(
      name: "Manual Checking",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )

    Rails.cache.expects(:read).with(mercury_cache_key(@second_item)).returns(nil)
    Rails.cache.expects(:write).with(mercury_cache_key(@second_item), mercury_accounts_payload, expires_in: 5.minutes)

    provider = mock("mercury_provider")
    provider.expects(:get_accounts).returns(accounts: mercury_accounts_payload)
    Provider::Mercury.expects(:new)
      .with(@second_item.token, base_url: @second_item.effective_base_url)
      .returns(provider)

    get select_existing_account_mercury_items_url, params: {
      mercury_item_id: @second_item.id,
      account_id: account.id
    }

    assert_response :success
    assert_includes @response.body, %(name="mercury_item_id")
    assert_includes @response.body, %(value="#{@second_item.id}")
  end

  test "link accounts uses selected mercury item and allows duplicate upstream ids across items" do
    @existing_item.mercury_accounts.create!(
      account_id: "shared_mercury_account",
      name: "Shared Checking",
      currency: "USD",
      current_balance: 1000
    )

    provider = mock("mercury_provider")
    provider.expects(:get_accounts).returns(accounts: mercury_accounts_payload)
    Provider::Mercury.expects(:new)
      .with(@second_item.token, base_url: @second_item.effective_base_url)
      .returns(provider)

    assert_difference -> { @second_item.mercury_accounts.where(account_id: "shared_mercury_account").count }, 1 do
      assert_difference "AccountProvider.count", 1 do
        post link_accounts_mercury_items_url, params: {
          mercury_item_id: @second_item.id,
          account_ids: [ "shared_mercury_account" ],
          accountable_type: "Depository"
        }
      end
    end

    assert_redirected_to accounts_path
    assert_equal 1, @existing_item.mercury_accounts.where(account_id: "shared_mercury_account").count
  end

  test "link accounts does not silently use the first connection when multiple items exist" do
    assert_no_difference "MercuryAccount.count" do
      assert_no_difference "Account.count" do
        post link_accounts_mercury_items_url, params: {
          account_ids: [ "shared_mercury_account" ],
          accountable_type: "Depository"
        }
      end
    end

    assert_redirected_to settings_providers_path
    assert_equal "Choose a Mercury connection before linking accounts.", flash[:alert]
  end

  test "link existing account does not silently use the first connection when multiple items exist" do
    account = @family.accounts.create!(
      name: "Manual Checking",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )

    assert_no_difference "MercuryAccount.count" do
      assert_no_difference "AccountProvider.count" do
        post link_existing_account_mercury_items_url, params: {
          account_id: account.id,
          mercury_account_id: "shared_mercury_account"
        }
      end
    end

    assert_redirected_to settings_providers_path
    assert_equal "Choose a Mercury connection before linking accounts.", flash[:alert]
  end

  test "sync only queues a sync for the selected mercury item" do
    assert_difference -> { Sync.where(syncable: @second_item).count }, 1 do
      assert_no_difference -> { Sync.where(syncable: @existing_item).count } do
        post sync_mercury_item_url(@second_item)
      end
    end

    assert_response :redirect
  end

  # link_existing_account looks the Mercury account up by its upstream
  # account_id, while the shared tests post the record id, so the two are equal.
  include ProviderLinkAuthorizationTests
  provider_link_authorization_tests(
    select_url: :select_existing_account_mercury_items_url,
    link_url: :link_existing_account_mercury_items_url,
    target: ->(owner) {
      @family.accounts.create!(owner: owner, name: "Manual Checking", balance: 0, currency: "USD",
                               accountable: Depository.new)
    },
    provider_account: -> {
      id = SecureRandom.uuid
      @second_item.mercury_accounts.create!(id: id, account_id: id, name: "Mercury Checking",
                                            currency: "USD", current_balance: 1000)
    },
    provider_param: :mercury_account_id,
    params: -> { { mercury_item_id: @second_item.id } },
    prepare: -> {
      accounts = @second_item.mercury_accounts.reload.map do |mercury_account|
        { id: mercury_account.account_id, name: mercury_account.name, status: "active", currentBalance: 1000 }
      end
      Provider::Mercury.stubs(:new).returns(stub(get_accounts: { accounts: accounts }))
    },
    refused_as_missing: "mercury_items"
  )

  test "select existing account offers Mercury for an unlinked CreditCard account" do
    credit_card = @family.accounts.create!(
      name: "Manual Mercury Card",
      balance: 0,
      currency: "USD",
      accountable: CreditCard.new
    )

    get select_provider_account_url(credit_card)
    assert_response :success
    assert_select "a[href=?]", select_existing_account_mercury_items_path(
      mercury_item_id: @second_item.id,
      account_id: credit_card.id
    )
  end

  test "setup_accounts includes CreditCard option and complete_account_setup links a CreditCard" do
    Provider::Mercury.any_instance.stubs(:get_accounts).returns(accounts: [])
    mercury_credit = @second_item.mercury_accounts.create!(
      account_id: "cred_setup_1",
      name: "Mercury Credit",
      currency: "USD",
      current_balance: -300.0,
      raw_payload: { id: "cred_setup_1", name: "Mercury Credit", kind: "credit", type: "credit", currentBalance: -300.0 }
    )

    get setup_accounts_mercury_item_url(@second_item)
    assert_response :success
    assert_select "div[data-account-type-selector-account-id-value='#{mercury_credit.id}']" do
      assert_select "[data-select-target='option'][data-value='CreditCard']", count: 1
      assert_select "[data-select-target='option'][data-value='Depository']", count: 0
    end

    assert_difference "AccountProvider.count", 1 do
      post complete_account_setup_mercury_item_url(@second_item), params: {
        account_types: { mercury_credit.id => "CreditCard" }
      }
    end

    assert_redirected_to accounts_path
    created = mercury_credit.reload.current_account
    assert_equal "CreditCard", created.accountable_type
    assert_equal "credit_card", created.accountable.subtype
    assert_in_delta 300.0, created.balance, 0.01
  end

  test "setup_accounts omits CreditCard for checking and complete_account_setup rejects mismatched types" do
    Provider::Mercury.any_instance.stubs(:get_accounts).returns(accounts: [])
    mercury_checking = @second_item.mercury_accounts.create!(
      account_id: "dep_setup_1",
      name: "Mercury Checking",
      currency: "USD",
      current_balance: 1000.0,
      raw_payload: { id: "dep_setup_1", name: "Mercury Checking", kind: "checking", type: "checking", currentBalance: 1000.0 }
    )
    mercury_credit = @second_item.mercury_accounts.create!(
      account_id: "cred_setup_mismatch",
      name: "Mercury Credit",
      currency: "USD",
      current_balance: -300.0,
      raw_payload: { id: "cred_setup_mismatch", name: "Mercury Credit", kind: "credit", type: "credit", currentBalance: -300.0 }
    )

    get setup_accounts_mercury_item_url(@second_item)
    assert_response :success
    assert_select "div[data-account-type-selector-account-id-value='#{mercury_checking.id}']" do
      assert_select "[data-select-target='option'][data-value='Depository']", count: 1
      assert_select "[data-select-target='option'][data-value='CreditCard']", count: 0
    end
    assert_select "div[data-account-type-selector-account-id-value='#{mercury_credit.id}']" do
      assert_select "[data-select-target='option'][data-value='CreditCard']", count: 1
      assert_select "[data-select-target='option'][data-value='Depository']", count: 0
    end

    assert_no_difference "Account.count" do
      assert_no_difference "AccountProvider.count" do
        post complete_account_setup_mercury_item_url(@second_item), params: {
          account_types: {
            mercury_checking.id => "CreditCard",
            mercury_credit.id => "Depository"
          }
        }
      end
    end

    assert_redirected_to accounts_path
    assert_equal I18n.t("mercury_items.complete_account_setup.all_skipped"), flash[:alert]
  end

  test "link_existing_account links an existing CreditCard account to a credit account" do
    credit_card = @family.accounts.create!(
      name: "Manual Mercury Card",
      balance: 0,
      currency: "USD",
      accountable: CreditCard.new
    )

    provider = mock("mercury_provider")
    provider.expects(:get_accounts).returns(accounts: [
      {
        id: "cred_existing_1",
        name: "Mercury Credit",
        status: "active",
        kind: "credit",
        type: "credit",
        currentBalance: -200.0
      }
    ])
    Provider::Mercury.expects(:new)
      .with(@second_item.token, base_url: @second_item.effective_base_url)
      .returns(provider)

    assert_difference "AccountProvider.count", 1 do
      post link_existing_account_mercury_items_url, params: {
        mercury_item_id: @second_item.id,
        account_id: credit_card.id,
        mercury_account_id: "cred_existing_1"
      }
    end

    assert_redirected_to accounts_path
    assert_equal "cred_existing_1", credit_card.reload.account_providers.first.provider.account_id
  end

  test "link_accounts creates a CreditCard account from a selected credit account" do
    provider = mock("mercury_provider")
    provider.expects(:get_accounts).returns(accounts: [
      {
        id: "cred_link_1",
        name: "Mercury Credit",
        status: "active",
        kind: "credit",
        type: "credit",
        currentBalance: -150.0
      }
    ])
    Provider::Mercury.expects(:new)
      .with(@second_item.token, base_url: @second_item.effective_base_url)
      .returns(provider)

    assert_difference -> { @family.accounts.where(accountable_type: "CreditCard").count }, 1 do
      post link_accounts_mercury_items_url, params: {
        mercury_item_id: @second_item.id,
        account_ids: [ "cred_link_1" ],
        accountable_type: "CreditCard"
      }
    end

    assert_redirected_to accounts_path
  end

  test "select_accounts filters choices by accountable_type" do
    mixed_accounts = [
      { id: "dep_1", name: "Main Checking", status: "active", type: "checking", kind: "checking" },
      { id: "cred_1", name: "Mercury Credit", status: "active", type: "credit", kind: "credit" }
    ]

    Rails.cache.expects(:read).twice.returns(mixed_accounts)

    get select_accounts_mercury_items_url, params: {
      mercury_item_id: @second_item.id,
      accountable_type: "CreditCard"
    }
    assert_response :success
    assert_includes @response.body, "cred_1"
    assert_not_includes @response.body, "dep_1"

    get select_accounts_mercury_items_url, params: {
      mercury_item_id: @second_item.id,
      accountable_type: "Depository"
    }
    assert_response :success
    assert_includes @response.body, "dep_1"
    assert_not_includes @response.body, "cred_1"
  end

  test "link_existing_account refuses linking a checking account to a CreditCard" do
    credit_card = @family.accounts.create!(
      name: "Manual Mercury Card",
      balance: 0,
      currency: "USD",
      accountable: CreditCard.new
    )

    provider = mock("mercury_provider")
    provider.expects(:get_accounts).returns(accounts: mercury_accounts_payload)
    Provider::Mercury.expects(:new)
      .with(@second_item.token, base_url: @second_item.effective_base_url)
      .returns(provider)

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_mercury_items_url, params: {
        mercury_item_id: @second_item.id,
        account_id: credit_card.id,
        mercury_account_id: "shared_mercury_account"
      }
    end

    assert_redirected_to accounts_path
    assert_equal I18n.t("mercury_items.link_existing_account.provider_account_not_found"), flash[:alert]
  end

  test "select_existing_account shows no_accounts_found when no Mercury account matches CreditCard" do
    credit_card = @family.accounts.create!(
      name: "Manual Mercury Card",
      balance: 0,
      currency: "USD",
      accountable: CreditCard.new
    )

    Rails.cache.expects(:read).with(mercury_cache_key(@second_item)).returns(mercury_accounts_payload)

    get select_existing_account_mercury_items_url, params: {
      mercury_item_id: @second_item.id,
      account_id: credit_card.id
    }

    assert_redirected_to accounts_path
    assert_equal I18n.t("mercury_items.select_accounts.no_accounts_found"), flash[:alert]
  end

  private

    def mercury_accounts_payload
      [
        {
          id: "shared_mercury_account",
          nickname: "Shared Checking",
          name: "Shared Checking",
          status: "active",
          type: "checking",
          currentBalance: 1000
        }
      ]
    end

    def mercury_cache_key(mercury_item)
      MercuryItem::AccountFlow.cache_key(@family, mercury_item)
    end
end
