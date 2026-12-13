require "test_helper"

# Tests that the discovery pass (perform_account_discovery) does not accumulate
# unbounded transaction history into raw_transactions_payload.
#
# Root cause context: fetch_accounts_data(start_date: nil) returns every
# transaction the institution has ever seen.  Before the fix, those were merged
# into raw_transactions_payload, so entries the user deleted or excluded would
# reappear on the next sync.  The fix passes `transactions: nil` to import_account
# during the discovery pass so only account metadata and balances are stored.
class SimplefinItem::ImporterDiscoveryTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item   = SimplefinItem.create!(family: @family, name: "SF Discovery", access_url: "https://example.com/access")
    @sync   = Sync.create!(syncable: @item)
  end

  test "discovery pass does not populate raw_transactions_payload" do
    old_posted    = 90.days.ago.to_i
    recent_posted = 5.days.ago.to_i

    provider = stub_provider_with_transactions([
      { "id" => "TRN-old",    "posted" => old_posted,    "amount" => "-10.00", "description" => "Old",    "payee" => "Old" },
      { "id" => "TRN-recent", "posted" => recent_posted, "amount" => "-20.00", "description" => "Recent", "payee" => "Recent" }
    ])

    importer = SimplefinItem::Importer.new(@item, simplefin_provider: provider, sync: @sync)
    importer.send(:perform_account_discovery)

    sfa = @item.simplefin_accounts.find_by(account_id: "ACT-disc-001")
    assert_not_nil sfa, "SimplefinAccount should be created by discovery"
    assert_empty sfa.raw_transactions_payload.to_a,
      "discovery pass must not store transactions in raw_transactions_payload"
  end

  test "discovery pass does not overwrite transactions written by a prior date-windowed fetch" do
    # Simulate an account that already has a transaction from a regular sync
    existing_sfa = @item.simplefin_accounts.create!(
      name: "Checking", account_id: "ACT-disc-001",
      currency: "USD", account_type: "checking", current_balance: 500,
      raw_transactions_payload: [
        { "id" => "TRN-existing", "posted" => 5.days.ago.to_i, "amount" => "-15.00",
          "description" => "Already synced", "payee" => "Shop" }
      ]
    )

    # Discovery returns the same account with historical transactions
    provider = stub_provider_with_transactions([
      { "id" => "TRN-history", "posted" => 90.days.ago.to_i, "amount" => "-99.00",
        "description" => "Historical", "payee" => "Old Store" }
    ])

    importer = SimplefinItem::Importer.new(@item, simplefin_provider: provider, sync: @sync)
    importer.send(:perform_account_discovery)

    existing_sfa.reload
    ids = existing_sfa.raw_transactions_payload.to_a.map { |t| t["id"] || t[:id] }
    assert_includes ids, "TRN-existing", "pre-existing transaction must be preserved"
    assert_not_includes ids, "TRN-history", "historical transaction from discovery must not be added"
  end

  private

    def stub_provider_with_transactions(transactions)
      provider = Object.new
      provider.define_singleton_method(:get_accounts) do |_access_url, **_opts|
        {
          accounts: [
            {
              id: "ACT-disc-001", name: "Checking", currency: "USD",
              balance: "500.00", "balance-date": Time.current.to_i,
              transactions: transactions
            }
          ]
        }
      end
      provider
    end
end
