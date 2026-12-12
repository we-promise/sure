require "test_helper"

class Transactions::BulkDeletionsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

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

  test "deleting only the fabricated counterpart keeps the next sync from recreating it" do
    accounts(:loan).update!(account_identifier: "DE89370400440532013000") # pipelock:ignore IBAN
    outflow_entry = accounts(:depository).entries.create!(
      name: "Loan payment", amount: 500, currency: "USD", date: Date.current,
      entryable: Transaction.new(counterparty_identifier_scheme: "IBAN", counterparty_identifier_last4: "3000", counterparty_own_account: accounts(:loan))
    )
    @user.family.auto_create_missing_transfer_counterparts!
    fabricated_entry = Transfer.find_by!(outflow_transaction_id: outflow_entry.entryable_id).inflow_transaction.entry

    post transactions_bulk_deletion_url, params: { bulk_delete: { entry_ids: [ fabricated_entry.id ] } }

    assert_not Entry.exists?(fabricated_entry.id)
    assert outflow_entry.entryable.reload.extra["counterparty_transfer_suggestion_dismissed"]
    assert_no_difference "Entry.count" do
      @user.family.auto_create_missing_transfer_counterparts!
    end
  end

  test "bulk delete of an outflow also removes its fabricated transfer counterpart" do
    accounts(:loan).update!(account_identifier: "DE89370400440532013000") # pipelock:ignore IBAN
    outflow_entry = accounts(:depository).entries.create!(
      name: "Loan payment", amount: 500, currency: "USD", date: Date.current,
      entryable: Transaction.new(counterparty_identifier_scheme: "IBAN", counterparty_identifier_last4: "3000", counterparty_own_account: accounts(:loan))
    )
    @user.family.auto_create_missing_transfer_counterparts!
    fabricated_entry = Transfer.find_by!(outflow_transaction_id: outflow_entry.entryable_id).inflow_transaction.entry

    post transactions_bulk_deletion_url, params: { bulk_delete: { entry_ids: [ outflow_entry.id ] } }

    assert_redirected_to transactions_url
    assert_not Entry.exists?(fabricated_entry.id)
  end

  test "bulk delete of an outflow and its fabricated transfer counterpart together" do
    accounts(:loan).update!(account_identifier: "DE89370400440532013000") # pipelock:ignore IBAN
    outflow_entry = accounts(:depository).entries.create!(
      name: "Loan payment", amount: 500, currency: "USD", date: Date.current,
      entryable: Transaction.new(counterparty_identifier_scheme: "IBAN", counterparty_identifier_last4: "3000", counterparty_own_account: accounts(:loan))
    )
    @user.family.auto_create_missing_transfer_counterparts!
    fabricated_entry = Transfer.find_by!(outflow_transaction_id: outflow_entry.entryable_id).inflow_transaction.entry

    assert_difference [ "Transaction.count", "Entry.count" ], -2 do
      post transactions_bulk_deletion_url, params: {
        bulk_delete: { entry_ids: [ outflow_entry.id, fabricated_entry.id ] }
      }
    end

    assert_redirected_to transactions_url
    assert_not Transfer.exists?(outflow_transaction_id: outflow_entry.entryable_id)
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
end
