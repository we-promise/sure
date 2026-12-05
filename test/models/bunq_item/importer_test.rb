require "test_helper"

class BunqItem::ImporterTest < ActiveSupport::TestCase
  # Stands in for Provider::Bunq so the import path is exercised without HTTP.
  class FakeBunqProvider
    attr_reader :payment_calls

    def initialize(accounts:, payments: {})
      @accounts = accounts
      @payments = payments
      @payment_calls = []
    end

    def list_monetary_accounts
      @accounts
    end

    def list_payments(monetary_account_id, since: nil)
      @payment_calls << { monetary_account_id: monetary_account_id, since: since }
      @payments.fetch(monetary_account_id, [])
    end
  end

  setup do
    @family = families(:empty)
    @item = BunqItem.create!(family: @family, name: "bunq", api_key: "sandbox_key")
  end

  test "stores every monetary account and prunes one that disappeared upstream" do
    stale = BunqAccount.create!(
      bunq_item: @item, bunq_account_id: "999", name: "Closed account", currency: "EUR", current_balance: 1
    )
    provider = FakeBunqProvider.new(accounts: [ account_payload ])

    BunqItem::Importer.new(@item, bunq_provider: provider).import

    assert_nil BunqAccount.find_by(id: stale.id), "an account bunq no longer reports should be pruned"

    account = @item.bunq_accounts.sole
    assert_equal "3869952", account.bunq_account_id
    assert_equal "Bank Account", account.name
    assert_equal 88.0, account.current_balance.to_f
    assert_equal "EUR", account.currency
    assert_equal "checking", account.account_type
    assert_equal "NL00BUNQ0000000001", account.account_number
  end

  test "only fetches payments for accounts the user linked" do
    account = BunqAccount.create!(
      bunq_item: @item, bunq_account_id: "3869952", name: "Bank Account", currency: "EUR", current_balance: 88
    )
    provider = FakeBunqProvider.new(accounts: [ account_payload ], payments: { "3869952" => [ payment_payload ] })

    BunqItem::Importer.new(@item, bunq_provider: provider).import
    assert_empty provider.payment_calls, "discovery must not spend the payment rate limit on unlinked accounts"

    linked = Account.create!(
      family: @family, name: "bunq", accountable: Depository.new(subtype: "checking"), balance: 0, currency: "EUR"
    )
    AccountProvider.create!(account: linked, provider: account)

    BunqItem::Importer.new(@item, bunq_provider: provider).import

    assert_equal 1, provider.payment_calls.size
    assert_equal "3869952", provider.payment_calls.first[:monetary_account_id]
    assert_equal 1, account.reload.raw_transactions_payload.size
  end

  private

    def account_payload
      JSON.parse(Rails.root.join("test/fixtures/files/bunq/accounts.json").read).first
    end

    # A date chosen in the setup form is where the history begins, not a window
    # that is re-read on every sync.
    test "a chosen start date only widens the first sync" do
      account = BunqAccount.create!(
        bunq_item: @item, bunq_account_id: "3869952", name: "Bank Account", currency: "EUR",
        current_balance: 88, account_number: "NL00BUNQ0000000001"
      )
      linked = Account.create!(
        family: @family, name: "bunq", accountable: Depository.new(subtype: "checking"), balance: 0, currency: "EUR"
      )
      AccountProvider.create!(account: linked, provider: account)
      @item.update!(sync_start_date: Date.new(2024, 1, 1))
      @item.syncs.create!(status: "completed", completed_at: Time.zone.parse("2026-11-30 12:00"))
      provider = FakeBunqProvider.new(accounts: [ account_payload ], payments: { "3869952" => [ payment_payload ] })
      importer = BunqItem::Importer.new(@item, bunq_provider: provider)

      assert_equal Date.new(2024, 1, 1), importer.send(:calculate_transaction_start_date, account),
        "the first sync starts where the person said the history starts"

      account.update!(raw_transactions_payload: Array.new(12) { payment_payload })
      importer = BunqItem::Importer.new(@item.reload, bunq_provider: provider)

      assert_equal Date.new(2026, 11, 23), importer.send(:calculate_transaction_start_date, account.reload),
        "later syncs walk back a week instead of re-paging the whole range"
    end

    def payment_payload
      JSON.parse(Rails.root.join("test/fixtures/files/bunq/payments.json").read).first
    end
end
