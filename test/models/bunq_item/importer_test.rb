require "test_helper"

class BunqItem::ImporterTest < ActiveSupport::TestCase
  # Stands in for Provider::Bunq so the import path is exercised without HTTP.
  class FakeBunqProvider
    attr_reader :payment_calls

    def initialize(accounts:, payments: {}, payments_error: nil)
      @accounts = accounts
      @payments = payments
      @payments_error = payments_error
      @payment_calls = []
    end

    def list_monetary_accounts
      @accounts
    end

    def list_payments(monetary_account_id, since: nil)
      @payment_calls << { monetary_account_id: monetary_account_id, since: since }
      raise @payments_error if @payments_error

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

  test "a payment booked on the start date in the family's timezone is kept" do
    @family.update!(timezone: "Europe/Berlin")
    account = linked_account
    @item.update!(sync_start_date: Date.new(2024, 1, 2))
    # 2024-01-01 23:30 UTC is 2024-01-02 00:30 in Berlin: the processor books it on
    # the start date, so the importer must not filter it out as a UTC 2024-01-01 row.
    payment = payment_payload.merge("created" => "2024-01-01 23:30:00.000000")
    provider = FakeBunqProvider.new(accounts: [ account_payload ], payments: { "3869952" => [ payment ] })

    BunqItem::Importer.new(@item, bunq_provider: provider).import

    assert_equal 1, account.reload.raw_transactions_payload.size,
      "a payment created on the previous UTC day still books on the start date locally"
  end

  test "a truncated payment history reports the failure without queueing a resync" do
    linked_account
    sync = @item.syncs.create!(status: "syncing")
    provider = FakeBunqProvider.new(
      accounts: [ account_payload ],
      payments_error: Provider::Bunq::HistoryTruncatedError.new("too many payments", :history_truncated)
    )

    result = BunqItem::Importer.new(@item, bunq_provider: provider, sync: sync).import

    assert_not result[:success], "a window too large to read is not a successful import"
    assert_match(/too many payments/, result[:errors].sole[:message])
    assert_not sync.reload.full_resync_requested,
      "re-reading a range that is too large would fail the same way and loop"
  end

  # A date chosen in the setup form is where the history begins, not a window
  # that is re-read on every sync.
  test "a chosen start date only widens the first sync" do
    account = linked_account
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

  private

    def linked_account
      account = BunqAccount.create!(
        bunq_item: @item, bunq_account_id: "3869952", name: "Bank Account", currency: "EUR",
        current_balance: 88, account_number: "NL00BUNQ0000000001"
      )
      linked = Account.create!(
        family: @family, name: "bunq", accountable: Depository.new(subtype: "checking"), balance: 0, currency: "EUR"
      )
      AccountProvider.create!(account: linked, provider: account)
      account
    end

    def account_payload
      JSON.parse(Rails.root.join("test/fixtures/files/bunq/accounts.json").read).first
    end

    def payment_payload
      JSON.parse(Rails.root.join("test/fixtures/files/bunq/payments.json").read).first
    end
end
