require "test_helper"

class BunqItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = BunqItem.create!(family: @family, name: "bunq", api_key: "sandbox_key")
    @bunq_account = BunqAccount.create!(
      bunq_item: @item, bunq_account_id: "3869952", name: "Bank Account", currency: "EUR", current_balance: 88.0
    )
  end

  # The sync button on /accounts runs this class, so it is the chain that matters for
  # "usable in the app": import, process the linked account, schedule the balance sync.
  test "runs the import and reports the unlinked account as needing setup" do
    @item.stubs(:import_latest_bunq_data).returns({ success: true })

    sync = run_sync

    assert_equal 1, sync.sync_stats["unlinked_accounts"]
    assert @item.reload.pending_account_setup?
  end

  test "imports payments into the linked account and stops asking for setup" do
    account = Account.create!(
      family: @family, name: "bunq", accountable: Depository.new(subtype: "checking"), balance: 0, currency: "EUR"
    )
    AccountProvider.create!(account: account, provider: @bunq_account)
    @bunq_account.update!(
      raw_transactions_payload: [ JSON.parse(Rails.root.join("test/fixtures/files/bunq/payments.json").read).first ]
    )
    @item.stubs(:import_latest_bunq_data).returns({ success: true })

    run_sync

    assert_equal 1, account.reload.entries.where(source: "bunq").count
    refute @item.reload.pending_account_setup?
  end

  # Both legs of a move between two of the item's own accounts exist only after
  # process_accounts has imported them, so the linking belongs at the end of the sync —
  # not in the fetch, where the payloads are only stored.
  test "links a move between two of the item's own accounts" do
    main = link_bunq_account(@bunq_account, iban: "NL00BUNQ0000000001", name: "Main")
    savings = link_bunq_account(
      BunqAccount.create!(
        bunq_item: @item, bunq_account_id: "3869953", name: "Savings", currency: "EUR", current_balance: 0
      ),
      iban: "NL00BUNQ0000000002", name: "Savings"
    )
    @bunq_account.update!(
      raw_transactions_payload: [ move_payload(id: 11, value: "-25.00", counterparty_iban: savings.account_number) ]
    )
    savings.update!(
      raw_transactions_payload: [ move_payload(id: 12, value: "25.00", counterparty_iban: main.account_number) ]
    )
    @item.stubs(:import_latest_bunq_data).returns({ success: true })

    sync = run_sync

    transfer = Transfer.where(inflow_transaction_id: @family.transactions.select(:id)).sole
    assert transfer.confirmed?
    assert_equal 25, transfer.amount.to_i
    assert_equal 1, sync.sync_stats["transfers_linked"]
    assert_empty ProviderMerchant.where(source: "bunq"), "an own-account move names no payee"
  end

  test "marks the connection as needing an update when bunq rejects the key" do
    @item.stubs(:import_latest_bunq_data).raises(Provider::Bunq::AuthenticationError.new("key revoked", :unauthorized))

    assert_raises Provider::Bunq::AuthenticationError do
      run_sync
    end

    assert @item.reload.requires_update?
  end

  # An address bunq will not accept needs the user, not a retry: the connection has to
  # say so, otherwise the sync just looks broken.
  test "marks the connection as needing an update when bunq refuses the address" do
    @item.stubs(:import_latest_bunq_data).raises(
      Provider::Bunq::IpNotWhitelistedError.new(
        "User credentials are incorrect. Incorrect API key or IP address.", :ip_not_whitelisted
      )
    )
    sync = Sync.create!(syncable: @item)

    assert_raises Provider::Bunq::IpNotWhitelistedError do
      BunqItem::Syncer.new(@item.reload).perform_sync(sync)
    end

    assert @item.reload.requires_update?
    assert_includes sync.reload.sync_stats.to_s, "ip_not_whitelisted"
  end

  private

    def link_bunq_account(bunq_account, iban:, name:)
      bunq_account.update!(account_number: iban)
      account = Account.create!(
        family: @family, name: name, accountable: Depository.new(subtype: "checking"), balance: 0, currency: "EUR"
      )
      AccountProvider.create!(account: account, provider: bunq_account)
      bunq_account
    end

    # One bunq payment as the importer would have stored it: the peer account's IBAN is
    # the only thing that says the two legs are one move.
    def move_payload(id:, value:, counterparty_iban:, description: "Sparen")
      {
        "id" => id,
        "created" => "2026-12-01 10:00:00.000000",
        "amount" => { "value" => value, "currency" => "EUR" },
        "description" => description,
        "type" => "BUNQ",
        "sub_type" => "PAYMENT",
        "counterparty_alias" => { "iban" => counterparty_iban, "display_name" => "B.O. Lorenzen", "is_light" => false },
        "balance_after_mutation" => { "value" => "0.00", "currency" => "EUR" }
      }
    end

    def run_sync
      sync = Sync.create!(syncable: @item)
      BunqItem::Syncer.new(@item.reload).perform_sync(sync)
      sync.reload
    end
end
