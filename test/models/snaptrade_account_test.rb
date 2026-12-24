require "test_helper"

class SnaptradeAccountTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @family_a = families(:dylan_family)
    @family_b = families(:empty)

    @item_a = SnaptradeItem.create!(
      family: @family_a,
      name: "Family A Broker",
      client_id: "client_a",
      consumer_key: "key_a",
      status: "good"
    )

    @item_b = SnaptradeItem.create!(
      family: @family_b,
      name: "Family B Broker",
      client_id: "client_b",
      consumer_key: "key_b",
      status: "good"
    )
  end

  test "same snaptrade_account_id can be linked under different snaptrade_items" do
    SnaptradeAccount.create!(
      snaptrade_item: @item_a,
      snaptrade_account_id: "shared_snap_uuid_1",
      name: "IRA",
      currency: "USD",
      current_balance: 5000
    )

    assert_difference "SnaptradeAccount.count", 1 do
      SnaptradeAccount.create!(
        snaptrade_item: @item_b,
        snaptrade_account_id: "shared_snap_uuid_1",
        name: "IRA",
        currency: "USD",
        current_balance: 5000
      )
    end
  end

  test "same snaptrade_account_id cannot appear twice under the same snaptrade_item" do
    SnaptradeAccount.create!(
      snaptrade_item: @item_a,
      snaptrade_account_id: "dup_snap_uuid",
      name: "Brokerage",
      currency: "USD",
      current_balance: 1000
    )

    duplicate = SnaptradeAccount.new(
      snaptrade_item: @item_a,
      snaptrade_account_id: "dup_snap_uuid",
      name: "Brokerage",
      currency: "USD",
      current_balance: 1000
    )
    refute duplicate.valid?
    assert_includes duplicate.errors[:snaptrade_account_id], "has already been taken"

    assert_raises(ActiveRecord::RecordInvalid) do
      SnaptradeAccount.create!(
        snaptrade_item: @item_a,
        snaptrade_account_id: "dup_snap_uuid",
        name: "Brokerage",
        currency: "USD",
        current_balance: 1000
      )
    end
  end

  test "upsert_from_snaptrade! keeps the stored currency and brokerage name when the listing has neither" do
    account = SnaptradeAccount.create!(
      snaptrade_item: @item_a,
      snaptrade_account_id: "cad_account",
      name: "TFSA",
      brokerage_name: "Wealthsimple",
      currency: "CAD",
      current_balance: 100
    )

    account.upsert_from_snaptrade!({ "id" => "cad_account", "name" => "TFSA", "balance" => {} })
    account.reload

    assert_equal "CAD", account.currency
    assert_equal "Wealthsimple", account.brokerage_name
  end

  test "upsert_from_snaptrade! keeps the last total without a valuation and applies a reported zero" do
    account = SnaptradeAccount.create!(
      snaptrade_item: @item_a,
      snaptrade_account_id: "mortgage_account",
      name: "Mortgage",
      currency: "USD",
      current_balance: 250_000
    )

    account.upsert_from_snaptrade!({ "id" => "mortgage_account", "name" => "Mortgage", "balance" => {} })
    assert_equal 250_000, account.reload.current_balance

    account.upsert_from_snaptrade!({ "id" => "mortgage_account", "name" => "Mortgage", "balance" => { "total" => { "amount" => 0, "currency" => "USD" } } })
    assert_equal 0, account.reload.current_balance
  end

  test "upsert_balances! takes the balance currency when the listing reported none" do
    account = @item_a.snaptrade_accounts.new(snaptrade_account_id: "new_cad_deposit")
    account.upsert_from_snaptrade!({ "id" => "new_cad_deposit", "name" => "Chequing", "balance" => {} })
    assert_equal "USD", account.reload.currency

    account.upsert_balances!([ { "currency" => { "code" => "CAD" }, "cash" => 1000 } ])
    account.reload

    assert_equal "CAD", account.currency
    assert_equal 1000, account.cash_balance

    listed = @item_a.snaptrade_accounts.new(snaptrade_account_id: "listed_usd")
    listed.upsert_from_snaptrade!({ "id" => "listed_usd", "name" => "Brokerage", "balance" => { "total" => { "amount" => 10, "currency" => "USD" } } })
    listed.upsert_balances!([ { "currency" => { "code" => "CAD" }, "cash" => 5 } ])

    assert_equal "USD", listed.reload.currency, "a currency the listing reported is kept"
  end

  test "upsert_balances! keeps a reported currency through later listings without one" do
    account = @item_a.snaptrade_accounts.new(snaptrade_account_id: "usd_brokerage")
    account.upsert_from_snaptrade!({ "id" => "usd_brokerage", "name" => "Brokerage", "balance" => { "total" => { "amount" => 5000, "currency" => "USD" } } })

    2.times do
      account.upsert_from_snaptrade!({ "id" => "usd_brokerage", "name" => "Brokerage", "balance" => {} })
      account.upsert_balances!([ { "currency" => { "code" => "CAD" }, "cash" => 1000 } ])
      account = SnaptradeAccount.find(account.id)

      assert_equal "USD", account.currency
      assert_equal 5000, account.current_balance
      assert_equal "CAD", account.primary_cash_currency
    end
  end

  test "upsert_balances! can still replace an assumed currency on a later sync" do
    account = @item_a.snaptrade_accounts.new(snaptrade_account_id: "late_cad")
    # An amount without a currency, and a balances request that failed.
    account.upsert_from_snaptrade!({ "id" => "late_cad", "name" => "TFSA", "balance" => { "total" => { "amount" => 500, "currency" => nil } } })
    assert_equal "USD", account.reload.currency

    account = SnaptradeAccount.find(account.id)
    account.upsert_from_snaptrade!({ "id" => "late_cad", "name" => "TFSA", "balance" => {} })
    account.upsert_balances!([ { "currency" => { "code" => "CAD" }, "cash" => 500 } ])
    assert_equal "CAD", account.reload.currency

    # Identified once, it is no longer an assumption.
    account.upsert_from_snaptrade!({ "id" => "late_cad", "name" => "TFSA", "balance" => {} })
    account.upsert_balances!([ { "currency" => { "code" => "USD" }, "cash" => 20 } ])
    assert_equal "CAD", account.reload.currency
  end

  test "suggested_account_type maps SnapTrade account categories" do
    account = SnaptradeAccount.new(snaptrade_item: @item_a, name: "Account", currency: "USD")

    account.raw_payload = { "account_category" => "DEPOSIT" }
    assert_equal "Depository", account.suggested_account_type

    account.raw_payload = { "account_category" => "LOC", "raw_type" => "line_of_credit" }
    assert_equal "Loan", account.suggested_account_type

    account.raw_payload = { "account_category" => "LOC", "raw_type" => "CREDIT_CARD" }
    assert_equal "CreditCard", account.suggested_account_type

    account.raw_payload = { "account_category" => "MORTGAGE", "raw_type" => "MORTGAGE" }
    assert_equal "Loan", account.suggested_account_type

    account.raw_payload = { "account_category" => "INVESTMENT" }
    assert_equal "Investment", account.suggested_account_type

    account.raw_payload = { "account_category" => "INVESTMENT", "raw_type" => "CRYPTOCURRENCY" }
    assert_equal "Crypto", account.suggested_account_type

    account.raw_payload = {}
    assert_equal "Investment", account.suggested_account_type
  end

  # Regression: the after_destroy callback enqueues SnaptradeConnectionCleanupJob,
  # which references the account/item by id. If it is enqueued before the destroy
  # transaction commits (Rails 8.1's immediate-enqueue default), a worker can run
  # before COMMIT: its "do other accounts still share this authorization?" guard
  # then sees the not-yet-deleted row, skips the provider call, and leaks the
  # SnapTrade connection. Enqueuing must be deferred until commit.
  test "connection cleanup job is deferred until the destroy transaction commits" do
    account = SnaptradeAccount.create!(
      snaptrade_item: @item_a,
      snaptrade_account_id: "cleanup_uuid",
      snaptrade_authorization_id: "auth_cleanup",
      name: "Brokerage",
      currency: "USD",
      current_balance: 1000
    )

    enqueued_mid_transaction = nil

    ActiveRecord::Base.transaction do
      account.destroy!
      enqueued_mid_transaction = enqueued_jobs.any? { |job| job[:job] == SnaptradeConnectionCleanupJob }
    end

    assert_not enqueued_mid_transaction,
      "SnaptradeConnectionCleanupJob was enqueued before the destroy committed (would race COMMIT and leak the provider connection)"
    assert_enqueued_with job: SnaptradeConnectionCleanupJob
  end
end
