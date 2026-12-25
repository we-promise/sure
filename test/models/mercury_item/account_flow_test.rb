# frozen_string_literal: true

require "test_helper"

class MercuryItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    SyncJob.stubs(:perform_later)
    @family = families(:dylan_family)
    @mercury_item = mercury_items(:one)
  end

  test "account_type_options_for excludes CreditCard for checking and non-CreditCard for credit" do
    checking = @mercury_item.mercury_accounts.create!(
      account_id: "dep_opt_1",
      name: "Mercury Checking",
      currency: "USD",
      current_balance: 1000.0,
      raw_payload: { id: "dep_opt_1", name: "Mercury Checking", kind: "checking", type: "checking" }
    )
    credit = @mercury_item.mercury_accounts.create!(
      account_id: "cred_opt_1",
      name: "Mercury Credit",
      currency: "USD",
      current_balance: -300.0,
      raw_payload: { id: "cred_opt_1", name: "Mercury Credit", kind: "credit", type: "credit" }
    )

    flow = MercuryItem::AccountFlow.new(family: @family, item: @mercury_item)

    checking_types = flow.account_type_options_for(checking).map(&:last)
    credit_types = flow.account_type_options_for(credit).map(&:last)

    assert_includes checking_types, "Depository"
    assert_not_includes checking_types, "CreditCard"
    assert_equal %w[skip CreditCard], credit_types
  end

  test "complete_setup! rejects mismatched types and negates valid CreditCard balance" do
    checking = @mercury_item.mercury_accounts.create!(
      account_id: "dep_setup_flow",
      name: "Mercury Checking",
      currency: "USD",
      current_balance: 1000.0,
      raw_payload: { id: "dep_setup_flow", name: "Mercury Checking", kind: "checking", type: "checking" }
    )
    credit = @mercury_item.mercury_accounts.create!(
      account_id: "cred_setup_flow",
      name: "Mercury Credit",
      currency: "USD",
      current_balance: -300.0,
      raw_payload: { id: "cred_setup_flow", name: "Mercury Credit", kind: "credit", type: "credit" }
    )

    flow = MercuryItem::AccountFlow.new(family: @family, item: @mercury_item)
    result = flow.complete_setup!(
      account_types: {
        checking.id.to_s => "CreditCard",
        credit.id.to_s => "Depository"
      },
      account_subtypes: {}
    )

    assert_equal 0, result.created_count
    assert_equal 2, result.skipped_count

    valid_result = flow.complete_setup!(
      account_types: { credit.id.to_s => "CreditCard" },
      account_subtypes: {}
    )

    assert_equal 1, valid_result.created_count
    created = valid_result.created_accounts.first
    assert_equal "CreditCard", created.accountable_type
    assert_in_delta 300.0, created.balance, 0.01
  end

  test "link_new_accounts! and link_existing_account! re-validate account type after lookup by id" do
    checking_payload = { id: "dep_1", name: "Mercury Checking", status: "active", kind: "checking", type: "checking" }
    credit_payload = { id: "cred_1", name: "Mercury Credit", status: "active", kind: "credit", type: "credit" }

    flow = MercuryItem::AccountFlow.new(family: @family, item: @mercury_item)
    flow.stubs(:indexed_accounts).returns({ "dep_1" => checking_payload, "cred_1" => credit_payload })

    assert_no_difference "Account.count" do
      result = flow.link_new_accounts!(account_ids: [ "dep_1" ], accountable_type: "CreditCard")
      assert_equal 0, result.created_count
    end

    assert_no_difference "Account.count" do
      result = flow.link_new_accounts!(account_ids: [ "cred_1" ], accountable_type: "Depository")
      assert_equal 0, result.created_count
    end

    credit_card = @family.accounts.create!(name: "Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    assert_raises(ProviderItem::AccountFlow::AccountNotFoundError) do
      flow.link_existing_account!(account: credit_card, provider_account_id: "dep_1")
    end
  end

  test "transient /credit failure skips cache, shows retry message, and succeeds on retry" do
    dep_account = { id: "dep_1", name: "Checking", status: "active", kind: "checking", type: "checking" }
    cred_account = { id: "cred_1", name: "Mercury Credit", status: "active", kind: "credit", type: "credit" }

    stub_request(:get, %r{/api/v1/accounts\z})
      .to_return(status: 200, body: { accounts: [ dep_account ] }.to_json)
    stub_request(:get, %r{/api/v1/credit\z})
      .to_return(
        { status: 500, body: { errors: { message: "Server Error" } }.to_json },
        { status: 200, body: { creditAccounts: [ cred_account ] }.to_json }
      )

    cache_key = MercuryItem::AccountFlow.cache_key(@family, @mercury_item)
    Rails.cache.stubs(:read).with(cache_key).returns(nil)
    Rails.cache.expects(:write).with(cache_key, anything, expires_in: ProviderItem::AccountFlow::CACHE_TTL).once

    first_result = MercuryItem::AccountFlow.new(family: @family, item: @mercury_item)
                                           .select_accounts_result(accountable_type: "CreditCard")
    assert_equal :empty, first_result.status
    assert_equal I18n.t("mercury_items.select_accounts.credit_accounts_temporarily_unavailable"), first_result.message

    retry_result = MercuryItem::AccountFlow.new(family: @family, item: @mercury_item)
                                           .select_accounts_result(accountable_type: "CreditCard")
    assert retry_result.success?
    assert_equal [ "cred_1" ], retry_result.available_accounts.map { |a| a[:id] }
  end

  test "expected 403/404 /credit response stays cacheable and shows no_accounts_found" do
    dep_account = { id: "dep_1", name: "Checking", status: "active", kind: "checking", type: "checking" }

    stub_request(:get, %r{/api/v1/accounts\z})
      .to_return(status: 200, body: { accounts: [ dep_account ] }.to_json)
    stub_request(:get, %r{/api/v1/credit\z})
      .to_return(status: 403, body: { errors: { message: "Forbidden" } }.to_json)

    cache_key = MercuryItem::AccountFlow.cache_key(@family, @mercury_item)
    Rails.cache.stubs(:read).with(cache_key).returns(nil)
    Rails.cache.expects(:write).with(cache_key, anything, expires_in: ProviderItem::AccountFlow::CACHE_TTL).once

    assert_no_difference -> { DebugLogEntry.count } do
      result = MercuryItem::AccountFlow.new(family: @family, item: @mercury_item)
                                       .select_accounts_result(accountable_type: "CreditCard")
      assert_equal :empty, result.status
      assert_equal I18n.t("mercury_items.select_accounts.no_accounts_found"), result.message
    end
  end

  test "untyped payload is not offered as CreditCard in setup and complete_setup! skips it" do
    untyped = @mercury_item.mercury_accounts.create!(
      account_id: "untyped_1",
      name: "Mercury Untyped",
      currency: "USD",
      current_balance: 500.0,
      raw_payload: { id: "untyped_1", name: "Mercury Untyped" }
    )

    flow = MercuryItem::AccountFlow.new(family: @family, item: @mercury_item)
    offered_types = flow.account_type_options_for(untyped).map(&:last)

    assert_includes offered_types, "Depository"
    assert_not_includes offered_types, "CreditCard"

    result = assert_no_difference([ "Account.count", "AccountProvider.count" ]) do
      flow.complete_setup!(
        account_types: { untyped.id.to_s => "CreditCard" },
        account_subtypes: { untyped.id.to_s => "credit_card" }
      )
    end

    assert_equal 0, result.created_count
    assert_equal 1, result.skipped_count
  end

  test "a blocked IP address keeps Mercury's advice and names the address" do
    message = rejected_message(errorCode: "ipNotWhitelisted", ip: "203.0.113.7")

    assert_equal I18n.t("mercury_items.errors.ip_not_allowed", ip: "203.0.113.7"), message
    assert_includes message, "203.0.113.7"
  end

  test "an IP address missing from Mercury's answer is reported as unknown" do
    assert_equal I18n.t("mercury_items.errors.ip_not_allowed", ip: "unknown"), rejected_message(errorCode: "ipNotWhitelisted")
  end

  test "an answer that is not an IP address is not shown" do
    message = rejected_message(errorCode: "ipNotWhitelisted", ip: "synthetic " * 1_000)

    assert_equal I18n.t("mercury_items.errors.ip_not_allowed", ip: "unknown"), message
  end

  test "an address with an octet out of range is reported as unknown" do
    assert_equal I18n.t("mercury_items.errors.ip_not_allowed", ip: "unknown"), rejected_message(errorCode: "ipNotWhitelisted", ip: "999.1.1.1")
    assert_equal I18n.t("mercury_items.errors.ip_not_allowed", ip: "255.1.1.1"), rejected_message(errorCode: "ipNotWhitelisted", ip: "255.1.1.1")
  end

  test "a malformed token keeps Mercury's advice about the prefix" do
    assert_equal I18n.t("mercury_items.errors.malformed_token"), rejected_message(errorCode: "noTokenInDBButMaybeMalformed")
  end

  test "Mercury's advice is shown in German" do
    I18n.with_locale(:de) do
      assert_equal "Mercury lässt die IP-Adresse dieses Servers nicht zu (203.0.113.7). Trag sie im Mercury-Dashboard in die Whitelist des API-Tokens ein.",
                   rejected_message(errorCode: "ipNotWhitelisted", ip: "203.0.113.7")
      assert_equal "Mercury erkennt diesen Token nicht. Er muss mit dem Präfix 'secret-token:' beginnen.",
                   rejected_message(errorCode: "noTokenInDBButMaybeMalformed")
    end
  end

  test "any other rejected token gets the shared message" do
    assert_equal I18n.t("provider_items.provider_errors.unauthorized"), rejected_message(errorCode: "other", message: "synthetic text")
  end

  test "a rejection that is not JSON still gets the rejected message" do
    assert_equal I18n.t("provider_items.provider_errors.unauthorized"), rejected_message(body: "<html>synthetic page</html>")
  end

  private
    # What preloading reports when Mercury answers 401 with these errors.
    def rejected_message(body: nil, **errors)
      Provider::Mercury.stubs(:get).returns(stub(code: 401, body: body || { errors: errors }.to_json))
      MercuryItem::AccountFlow.new(family: @family, item: @mercury_item).preload_payload[:error_message]
    end
end
