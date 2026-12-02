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
end
