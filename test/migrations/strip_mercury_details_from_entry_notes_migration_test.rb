# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261205120000_strip_mercury_details_from_entry_notes")

class StripMercuryDetailsFromEntryNotesMigrationTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
  end

  test "clears a note that is only a details hash, in either inspect format" do
    card = mercury_entry("card", notes: '{"debitCardInfo" => {"id" => "card_test"}}')
    ach  = mercury_entry("ach", notes: '{"electronicRoutingInfo"=>{"accountNumber"=>"00001234", "routingNumber"=>"021000021"}}')

    run_migration

    assert_nil card.reload.notes
    assert_nil ach.reload.notes
  end

  test "keeps the memo in front of a details hash" do
    entry = mercury_entry("wire", notes: 'Vendor payment - {"domesticWireRoutingInfo" => {"accountNumber" => "00001234"}}')

    run_migration

    assert_equal "Vendor payment", entry.reload.notes
  end

  test "strips only the final details hash when the memo itself ends in a hash" do
    entry = mercury_entry("memo_hash", notes: 'Delivery - {"address"=>"warehouse"} - {"debitCardInfo"=>{"id"=>"card_test"}}')

    run_migration

    assert_equal 'Delivery - {"address"=>"warehouse"}', entry.reload.notes
  end

  test "does not overwrite a note edited after it was read" do
    entry = mercury_entry("raced", notes: '{"debitCardInfo" => {"id" => "card_test"}}')
    migration = StripMercuryDetailsFromEntryNotes.new
    ActiveRecord::Migration.suppress_messages do
      rows = migration.send(:candidate_rows)
      entry.update!(notes: "My own note")
      migration.send(:clean, rows)
    end

    assert_equal "My own note", entry.reload.notes
  end

  test "leaves other notes, edited notes and other providers alone" do
    memo   = mercury_entry("memo", notes: "Office supplies - Q1 restock")
    other  = mercury_entry("other", notes: '{"foo" => "bar"}')
    edited = mercury_entry("edited", notes: '{"debitCardInfo" => {"id" => "card_test"}}')
    edited.lock_attr!(:notes)
    plaid  = mercury_entry("plaid", notes: '{"debitCardInfo" => {"id" => "card_test"}}', source: "plaid", external_id: "plaid_tx")

    run_migration
    run_migration

    assert_equal "Office supplies - Q1 restock", memo.reload.notes
    assert_equal '{"foo" => "bar"}', other.reload.notes
    assert_equal '{"debitCardInfo" => {"id" => "card_test"}}', edited.reload.notes
    assert_equal '{"debitCardInfo" => {"id" => "card_test"}}', plaid.reload.notes
  end

  # A resync does not clear the old note: notes are only written when the
  # processor has a value, and a transaction without a memo now has none.
  test "cleans a note that reprocessing the transaction leaves in place" do
    mercury_account = MercuryItem.create!(family: @account.family, name: "Mercury", token: "test_token")
      .mercury_accounts.create!(name: "Mercury Checking", account_id: "acc_001", currency: "USD", current_balance: 0)
    AccountProvider.create!(provider: mercury_account, account: @account)
    entry = mercury_entry("tx_001", notes: '{"debitCardInfo" => {"id" => "card_test"}}')

    MercuryEntry::Processor.new(
      { "id" => "tx_001", "amount" => -10.0, "status" => "sent", "bankDescription" => "Coffee",
        "postedAt" => Date.current.iso8601, "createdAt" => Date.current.iso8601,
        "details" => { "debitCardInfo" => { "id" => "card_test" } } },
      mercury_account: mercury_account
    ).process
    assert_equal '{"debitCardInfo" => {"id" => "card_test"}}', entry.reload.notes

    run_migration

    assert_nil entry.reload.notes
  end

  private
    def mercury_entry(id, notes:, source: "mercury", external_id: nil)
      @account.entries.create!(
        date: Date.current,
        name: "Mercury transaction",
        amount: 10,
        currency: "USD",
        notes: notes,
        source: source,
        external_id: external_id || "mercury_#{id}",
        entryable: Transaction.new
      )
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages do
        StripMercuryDetailsFromEntryNotes.new.up
      end
    end
end
