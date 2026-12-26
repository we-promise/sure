require "test_helper"
require "support/bitcoin_wallet_test_helper"

class Transactions::BulkDeletionsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper
  include BitcoinWalletTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @entry = entries(:transaction)
  end

  test "bulk delete" do
    transactions = @user.family.entries.transactions
    delete_count = transactions.size

    assert_difference([ "Transaction.count", "Entry.count" ], -delete_count) do
      post transactions_bulk_deletion_url, params: {
        bulk_delete: {
          entry_ids: transactions.pluck(:id)
        }
      }
    end

    assert_redirected_to transactions_url
    assert_equal "#{delete_count} transactions deleted", flash[:notice]
  end

  test "bulk delete with rejected transfers" do
    entry = entries(:transaction)
    other_entry = entries(:transfer_out)

    # Create a rejected_transfer referencing the entry's transaction
    RejectedTransfer.create!(
      inflow_transaction: entry.entryable,
      outflow_transaction: other_entry.entryable
    )

    assert_difference "RejectedTransfer.count", -1 do
      assert_difference [ "Transaction.count", "Entry.count" ], -1 do
        post transactions_bulk_deletion_url, params: {
          bulk_delete: {
            entry_ids: [ entry.id ]
          }
        }
      end
    end

    assert_redirected_to transactions_url
    assert_equal "1 transaction deleted", flash[:notice]
  end

  test "bulk delete keeps a split whose part is linked as a transfer and deletes the rest" do
    parent = create_transaction(account: accounts(:depository), amount: 100, name: "Mortgage")
    part = parent.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    transfer = link_split_part_to_loan(part)

    post transactions_bulk_deletion_url, params: { bulk_delete: { entry_ids: [ parent.id, @entry.id ] } }

    assert Entry.exists?(parent.id)
    assert Transfer.exists?(transfer.id)
    assert_not Entry.exists?(@entry.id)
    assert_equal "1 transaction deleted", flash[:notice]
    assert_equal I18n.t("transactions.bulk_deletions.create.part_transferred", count: 1), flash[:alert]
  end

  test "bulk delete keeps a wallet trade, deletes the rest and syncs their accounts" do
    wallet = build_bitcoin_wallet(status: :active)
    wallet.create_account_provider!(account: wallet.account)
    managed = Account::ProviderImportAdapter.new(wallet.account).import_trade(
      security: wallet.security, quantity: 1, price: 20, amount: 20, currency: "USD", date: Date.current, source: "test")

    assert_enqueued_jobs 1, only: SyncJob do
      post transactions_bulk_deletion_url, params: { bulk_delete: { entry_ids: [ managed.id, @entry.id ] } }
    end

    assert_redirected_to transactions_url
    assert Entry.exists?(managed.id)
    assert_not Entry.exists?(@entry.id)
    assert_equal "1 transaction deleted", flash[:notice]
    assert_equal I18n.t("bitcoin_wallet.managed_position"), flash[:alert]
  end
end
