# frozen_string_literal: true

require "test_helper"

class OpenBankingIoItem::SyncerTest < ActiveSupport::TestCase
  include OpenBankingIoConnection

  setup do
    @item = create_open_banking_io_item
  end

  test "imports an account from the API to the ledger, and again without duplicates" do
    account = link_open_banking_io_account(@item, "a1").account
    stub_api(transactions: [ transaction_row("t1", amount: "12.34"), transaction_row("t2", amount: "500.00", creditDebitIndicator: "CRDT") ])

    2.times { sync }

    assert_equal [ [ "t1", 12.34 ], [ "t2", -500 ] ], account.entries.where(source: "open_banking_io").order(:external_id).pluck(:external_id, :amount)
    assert_equal 100.5, account.reload.balance
    assert_equal 1, account.valuations.current_anchor.count
  end

  test "says what the user has to do at open-banking.io, without failing the sync" do
    OpenBankingIoItem.any_instance.stubs(:import_latest_open_banking_io_data)
      .returns(success: true, accounts_failed: 0, transactions_failed: 0, accounts_missing: 1, reconnect_needed: 2, refresh_failed: 1, payment_required: true)

    assert_equal [
      "Bank updates are paused. Top up under Billing at open-banking.io.",
      "2 accounts have lost their bank connection. Reconnect the banks at open-banking.io, then sync again.",
      "1 linked account could not be read from open-banking.io. It may have been removed there, or need a newer credentials file.",
      "1 account could not be updated from its bank. Showing what open-banking.io already had."
    ], sync.sync_stats["errors"].pluck("message")
    assert_equal "Bank updates are paused. Top up under Billing at open-banking.io.", @item.reload.sync_status_summary

    OpenBankingIoItem.any_instance.stubs(:import_latest_open_banking_io_data).returns(success: true, accounts_failed: 0, transactions_failed: 0)
    travel 1.minute
    sync
    assert_equal I18n.t("open_banking_io_items.sync_status.no_accounts"), @item.reload.sync_status_summary
  end

  test "a rejected key, or one that opens nothing, fails the sync and asks for new credentials" do
    unreadable = [ { id: "a1", enc: seal({}, key: OpenSSL::PKey::EC.generate("prime256v1")) } ]

    [ { status: 401 }, { body: unreadable.to_json } ].each do |response|
      @item.update!(status: :good)
      stub_request(:get, "https://open-banking.io/api/accounts").to_return(response)

      error = assert_raises(ProviderItem::Syncer::SafeSyncError) { sync }

      assert_equal I18n.t("open_banking_io_items.syncer.credentials_invalid"), error.message
      assert @item.reload.credentials_update_required?
    end
  end

  test "one account that fails does not stop the others" do
    %w[a1 a2].each { |id| link_open_banking_io_account(@item, id).update!(raw_transactions_payload: []) }
    OpenBankingIoAccount::Processor.any_instance.stubs(:update_balance).raises(StandardError, "boom").then.returns(nil)

    assert_equal [ false, true ], @item.process_accounts.pluck(:success)
  end

  test "a skipped account no longer awaits setup" do
    @item.open_banking_io_accounts.create!(account_id: "a1", name: "Skipped", currency: "DKK", ignored: true)
    stub_api(transactions: [])

    sync

    assert_not @item.reload.pending_account_setup?
  end

  private
    def sync
      @item.syncs.create!.tap { |sync| @item.perform_sync(sync) }
    end

    def stub_api(transactions:)
      stub_request(:get, "https://open-banking.io/api/accounts").to_return_json(body: [ {
        id: "a1", aspspName: "Test Bank", aspspCountry: "DK", currency: "DKK", accountType: "CACC", needsReconnect: false,
        enc: seal({ accountName: "Daily" }), uidEnc: seal({ uid: "uid-a1" }), balances: [ { type: "ITBD", currency: "DKK", enc: seal({ amount: "100.50" }) } ]
      } ])
      stub_request(:post, "https://open-banking.io/api/sync").to_return_json(body: { failures: [] })
      stub_request(:get, %r{\Ahttps://open-banking\.io/api/accounts/a1/transactions}).to_return_json(body: { items: transactions, total: transactions.size, upcoming: [] })
    end

    def transaction_row(id, amount:, **overrides)
      { id: id, currency: "DKK", creditDebitIndicator: "DBIT", bookingDate: "2026-05-04", enc: seal({ amount: amount, remittanceInformation: id }) }.merge(overrides)
    end
end
