require "test_helper"

# Tests for perform_account_discovery transaction handling.
#
# The discovery pass fetches accounts with start_date: nil, which returns
# unbounded history. Transactions are ALWAYS stripped, regardless of account state:
#
#   - Merging unbounded history back would re-create entries the user deleted or excluded.
#   - Keeping discovery transactions corrupts the transaction-count delta that
#     import_with_chunked_history uses to gauge how far back to walk; a pre-populated
#     payload makes early chunks appear non-empty and adaptive stopping (removed) could
#     have halted the walk before older transactions were requested.
#   - Transactions for new accounts are populated by the date-bounded fetch that
#     immediately follows: import_with_chunked_history (first sync) or
#     backfill_uninitialized_linked_accounts (existing connection gaining a new account).
class SimplefinItem::ImporterDiscoveryTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item   = SimplefinItem.create!(family: @family, name: "SF Discovery", access_url: "https://example.com/access")
    @sync   = Sync.create!(syncable: @item)
  end

  test "discovery pass strips transactions for a newly discovered account" do
    provider = stub_provider_with_transactions([
      { "id" => "TRN-old",    "posted" => 60.days.ago.to_i, "amount" => "-10.00", "description" => "Old",    "payee" => "Old" },
      { "id" => "TRN-recent", "posted" => 5.days.ago.to_i,  "amount" => "-20.00", "description" => "Recent", "payee" => "Recent" }
    ])

    importer = SimplefinItem::Importer.new(@item, simplefin_provider: provider, sync: @sync)
    importer.send(:perform_account_discovery)

    sfa = @item.simplefin_accounts.find_by(account_id: "ACT-disc-001")
    assert_not_nil sfa, "SimplefinAccount should be created by discovery"
    assert_empty sfa.raw_transactions_payload.to_a,
      "discovery must not store transactions for a new account"
  end

  test "discovery pass strips transactions for an existing account with prior payload" do
    existing_sfa = @item.simplefin_accounts.create!(
      name: "Checking", account_id: "ACT-disc-001",
      currency: "USD", account_type: "checking", current_balance: 500,
      raw_transactions_payload: [
        { "id" => "TRN-existing", "posted" => 5.days.ago.to_i, "amount" => "-15.00",
          "description" => "Already synced", "payee" => "Shop" }
      ]
    )

    provider = stub_provider_with_transactions([
      { "id" => "TRN-history", "posted" => 90.days.ago.to_i, "amount" => "-99.00",
        "description" => "Historical", "payee" => "Old Store" }
    ])

    importer = SimplefinItem::Importer.new(@item, simplefin_provider: provider, sync: @sync)
    importer.send(:perform_account_discovery)

    existing_sfa.reload
    ids = existing_sfa.raw_transactions_payload.to_a.map { |t| t["id"] || t[:id] }
    assert_includes ids, "TRN-existing", "pre-existing transaction must be preserved"
    assert_not_includes ids, "TRN-history",
      "historical discovery transaction must not be added to an account with prior payload"
  end

  test "discovery strips transactions for all accounts regardless of prior payload state" do
    # Existing account A has prior transactions; account B is brand new.
    # Discovery must strip both — history is supplied by the date-bounded fetch that follows.
    @item.simplefin_accounts.create!(
      name: "Checking A", account_id: "ACT-existing",
      currency: "USD", account_type: "checking", current_balance: 1000,
      raw_transactions_payload: [
        { "id" => "TRN-a", "posted" => 5.days.ago.to_i, "amount" => "-50.00",
          "description" => "Existing", "payee" => "Shop" }
      ]
    )

    provider = stub_provider(accounts: [
      { id: "ACT-existing", name: "Checking A", currency: "USD", balance: "1000.00",
        "balance-date": Time.current.to_i,
        transactions: [ { "id" => "TRN-a-new", "posted" => 2.days.ago.to_i, "amount" => "-10.00",
                          "description" => "New", "payee" => "Shop" } ] },
      { id: "ACT-new-b", name: "Checking B", currency: "USD", balance: "500.00",
        "balance-date": Time.current.to_i,
        transactions: [ { "id" => "TRN-b-old", "posted" => 60.days.ago.to_i, "amount" => "-25.00",
                          "description" => "Old charge", "payee" => "Store" } ] }
    ])

    importer = SimplefinItem::Importer.new(@item, simplefin_provider: provider, sync: @sync)
    importer.send(:perform_account_discovery)

    # Account A: discovery transactions must not be added to existing payload
    sfa_a = @item.simplefin_accounts.find_by(account_id: "ACT-existing")
    ids_a = sfa_a.raw_transactions_payload.to_a.map { |t| t["id"] || t[:id] }
    assert_not_includes ids_a, "TRN-a-new", "discovery must not add transactions to existing account A"

    # Account B: also stripped — will be populated by the date-bounded backfill
    sfa_b = @item.simplefin_accounts.find_by(account_id: "ACT-new-b")
    assert_empty sfa_b.raw_transactions_payload.to_a,
      "discovery must not store transactions for new account B either"
  end

  test "regular sync backfills a newly linked account that discovery could not populate" do
    # Scenario: item already has account A synced. User adds account B to their
    # SimpleFIN bridge. Discovery runs with start_date: nil but the provider
    # returns no transactions for B on the unbounded call (some providers limit
    # unbounded responses). backfill_uninitialized_linked_accounts must then run
    # a date-bounded fetch and populate B's history.
    # Simulate a previous completed sync so last_synced_at is non-nil, routing to import_regular_sync.
    Sync.create!(syncable: @item, status: "completed", completed_at: 1.day.ago)

    # Account A: existing linked account with prior transactions.
    account_a = Account.create!(
      family: @family, name: "Checking A", currency: "USD", balance: 1000,
      accountable: Depository.new(subtype: "checking")
    )
    sfa_a = @item.simplefin_accounts.create!(
      name: "Checking A", account_id: "ACT-A", currency: "USD",
      account_type: "checking", current_balance: 1000,
      raw_transactions_payload: [
        { "id" => "TRN-A", "posted" => 5.days.ago.to_i,
          "amount" => "-10.00", "description" => "A existing", "payee" => "Shop" }
      ]
    )
    account_a.update!(simplefin_account_id: sfa_a.id)

    # Account B: linked but no transaction history yet.
    account_b = Account.create!(
      family: @family, name: "Checking B", currency: "USD", balance: 500,
      accountable: Depository.new(subtype: "checking")
    )
    sfa_b = @item.simplefin_accounts.create!(
      name: "Checking B", account_id: "ACT-B", currency: "USD",
      account_type: "checking", current_balance: 500,
      raw_transactions_payload: nil
    )
    account_b.update!(simplefin_account_id: sfa_b.id)

    # Provider returns no transactions for B on the unbounded discovery call,
    # but returns B's full history on any date-ranged call (backfill or regular sync).
    provider = stub_provider_discovery_vs_ranged(
      discovery_accounts: [
        { id: "ACT-A", name: "Checking A", currency: "USD", balance: "1000.00",
          "balance-date": Time.current.to_i, transactions: [] },
        { id: "ACT-B", name: "Checking B", currency: "USD", balance: "500.00",
          "balance-date": Time.current.to_i, transactions: [] }
      ],
      ranged_accounts: [
        { id: "ACT-A", name: "Checking A", currency: "USD", balance: "1000.00",
          "balance-date": Time.current.to_i,
          transactions: [{ "id" => "TRN-A-new", "posted" => 2.days.ago.to_i,
                           "amount" => "-5.00", "description" => "A new", "payee" => "Shop" }] },
        { id: "ACT-B", name: "Checking B", currency: "USD", balance: "500.00",
          "balance-date": Time.current.to_i,
          transactions: [
            { "id" => "TRN-B-old",    "posted" => 60.days.ago.to_i, "amount" => "-25.00",
              "description" => "Old", "payee" => "Store" },
            { "id" => "TRN-B-recent", "posted" => 3.days.ago.to_i,  "amount" => "-30.00",
              "description" => "Recent", "payee" => "Store" }
          ] }
      ]
    )

    importer = SimplefinItem::Importer.new(@item, simplefin_provider: provider, sync: @sync)
    importer.send(:import_regular_sync)

    sfa_b.reload
    ids_b = sfa_b.raw_transactions_payload.to_a.map { |t| t["id"] || t[:id] }
    assert_includes ids_b, "TRN-B-old",
      "backfill must capture the 60-day-old transaction that regular sync window misses"
    assert_includes ids_b, "TRN-B-recent",
      "backfill must capture the recent transaction for the newly linked account"
  end

  private

    def stub_provider_with_transactions(transactions)
      stub_provider(accounts: [
        { id: "ACT-disc-001", name: "Checking", currency: "USD",
          balance: "500.00", "balance-date": Time.current.to_i,
          transactions: transactions }
      ])
    end

    def stub_provider(accounts:)
      provider = Object.new
      provider.define_singleton_method(:get_accounts) do |_access_url, **_opts|
        { accounts: accounts }
      end
      provider
    end

    # Returns discovery_accounts on unbounded calls (start_date: nil).
    # For date-bounded calls, filters ranged_accounts to only transactions whose
    # posted timestamp falls within [start_date, end_date], mirroring real provider
    # behaviour.  This ensures the regular-sync window (≈31 days) cannot see the
    # 60-day-old transaction, so removing backfill_uninitialized_linked_accounts
    # would cause the test to fail.
    def stub_provider_discovery_vs_ranged(discovery_accounts:, ranged_accounts:)
      provider = Object.new
      provider.define_singleton_method(:get_accounts) do |_access_url, start_date: nil, end_date: nil, **_opts|
        if start_date.nil?
          { accounts: discovery_accounts }
        else
          windowed = ranged_accounts.map do |acct|
            txns = (acct[:transactions] || []).select do |tx|
              posted = tx["posted"] || tx[:posted]
              posted_time = posted.is_a?(Integer) ? Time.at(posted) : Time.parse(posted.to_s)
              posted_time >= start_date && (end_date.nil? || posted_time <= end_date)
            end
            acct.merge(transactions: txns)
          end
          { accounts: windowed }
        end
      end
      provider
    end
end
