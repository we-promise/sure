require "test_helper"

class SyncStats::PostedActivityTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include SqlQueryCapture

  setup do
    @account = families(:dylan_family).accounts.create!(name: "Synthetic checking", balance: 0, currency: "USD", accountable: Depository.new)
    @lunchflow = lunchflow_items(:one)
    @bank = @account.family.enable_banking_items.create!(name: "Bank", country_code: "DE", application_id: "app", client_certificate: "test")
  end

  test "a provider date is evidence only when its posted transaction is newer and unrepresented" do
    link = @bank.enable_banking_accounts.create!(uid: "a", currency: "USD", name: "Checking")
    AccountProvider.create!(provider: link, account: @account)
    entry = create_transaction(account: @account, source: "enable_banking", date: "2025-01-03", external_id: "enable_banking_imported")
    entry.entryable.update!(extra: { manual_merge: { merged_from_external_id: "enable_banking_merged" } })
    create_transaction(account: @account, source: "enable_banking", date: "2025-01-02", external_id: "enable_banking_excluded", excluded: true)
    create_transaction(account: @account, source: "enable_banking", date: "2025-01-21", entryable: Transaction.new(extra: { enable_banking: { pending: true } }))
    create_transaction(account: @account, date: 1.year.from_now.to_date)
    link.update!(raw_transactions_payload: [
      booking("missing", "2025-01-08"), booking("excluded", "2025-01-20"), booking("merged", "2025-01-18"),
      booking("missing-status", "2025-01-19").merge(status: "PDNG"), booking("hold", "2025-01-23").merge(_pending: true),
      booking(nil, "2025-01-24"), booking("broken", "2025-02-31"), booking("broken", "2025-01-30").merge(transaction_amount: "unknown")
    ])

    assert_equal({ "provider" => "2025-01-24", "missing" => "2025-01-08" }, bank_dates.fetch(@account.id))

    create_transaction(account: @account, source: "enable_banking", date: "2025-01-08", external_id: "enable_banking_missing")
    assert_equal({ "provider" => "2025-01-24" }, bank_dates.fetch(@account.id))
  end

  test "a missing sibling with a shared bank id is identifiable even after the plain id owner leaves the payload" do
    first = booking("shared", "2025-01-02").merge(entry_reference: "A")
    second = booking("shared", "2025-01-03").merge(entry_reference: "B", transaction_amount: { amount: "34", currency: "USD" })
    link = @bank.enable_banking_accounts.create!(uid: "a", currency: "USD", name: "Checking", raw_transactions_payload: [ first, second ])
    AccountProvider.create!(provider: link, account: @account)
    create_transaction(account: @account, source: "enable_banking", date: "2025-01-02", amount: 12, external_id: "enable_banking_shared",
      entryable: Transaction.new(provider_entry_reference: "A"))

    assert_equal "2025-01-03", bank_dates.fetch(@account.id)["missing"]
    link.update!(raw_transactions_payload: [ second ])
    assert_equal "2025-01-03", bank_dates.fetch(@account.id)["missing"]
  end

  test "a provider booking that remains pending in the ledger is missing unless protected" do
    link = @bank.enable_banking_accounts.create!(uid: "a", currency: "USD", name: "Checking", raw_transactions_payload: [ booking("settled", "2025-01-08") ])
    AccountProvider.create!(provider: link, account: @account)
    entry = create_transaction(account: @account, source: "enable_banking", date: "2025-01-07", external_id: "enable_banking_settled",
      entryable: Transaction.new(extra: { enable_banking: { pending: true } }))
    assert_equal({ "provider" => "2025-01-08", "missing" => "2025-01-08" }, bank_dates.fetch(@account.id))

    entry.update!(excluded: true)
    assert_equal({ "provider" => "2025-01-08" }, bank_dates.fetch(@account.id))
  end

  test "cutoffs, ignored accounts, absence of evidence and quiet accounts produce no warning" do
    link = @bank.enable_banking_accounts.create!(uid: "a", currency: "USD", name: "Checking", raw_transactions_payload: [ booking("old", "2025-01-05") ])
    @bank.enable_banking_accounts.create!(uid: "b", currency: "USD", name: "Ignored", ignored: true)
    AccountProvider.create!(provider: link, account: @account)
    assert_equal({ @account.id => { "provider" => "2025-01-05" } }, bank_dates(start_date: Date.new(2025, 1, 6)))

    link.update!(raw_transactions_payload: nil)
    create_transaction(account: @account, source: "enable_banking", date: "2023-01-01")
    assert_equal({ @account.id => {} }, bank_dates)
  end

  test "recollecting posted activity replaces the previous backfill cutoff" do
    sync = @lunchflow.syncs.create!(sync_stats: { "total_errors" => 1 })
    collector = LunchflowItem::Syncer.new(@lunchflow)
    configured_start = Date.new(2025, 1, 10)
    options = { provider_accounts: @lunchflow.lunchflow_accounts, source: "lunchflow", family: @lunchflow.family, configured_start_date: configured_start }
    collector.collect_posted_activity(sync, **options, start_date: Date.new(2025, 1, 1))
    assert_equal "2025-01-10", sync.reload.sync_stats["posted_activity_overridden_start_date"]

    collector.collect_posted_activity(sync, **options, start_date: configured_start)
    assert_nil sync.reload.sync_stats["posted_activity_overridden_start_date"]
    assert_equal 1, sync.sync_stats["total_errors"]
  end

  test "the latest ledger date includes migrated and excluded posted activity and leaves out pending and scheduled entries" do
    link = @bank.enable_banking_accounts.create!(uid: "a", currency: "USD", name: "Checking", raw_transactions_payload: [ booking("bank", "2025-04-04") ])
    AccountProvider.create!(provider: link, account: @account)
    create_transaction(account: @account, date: "2025-04-05")
    create_transaction(account: @account, source: "lunchflow", excluded: true, date: "2025-04-06")
    create_transaction(account: @account, date: "2025-04-07", entryable: Transaction.new(extra: { lunchflow: { pending: true } }))
    create_transaction(account: @account, date: 1.month.from_now.to_date)

    assert_equal Date.new(2025, 4, 6), SyncStats::PostedActivity.ledger_dates([ @account.id ]).fetch(@account.id)
    assert_equal({ "provider" => "2025-04-04" }, bank_dates.fetch(@account.id))
  end

  test "Lunch Flow counts posted rows without a pending flag and excludes flagged or unidentified holds" do
    data = { "id" => "settled", "date" => "2025-05-04", "amount" => 10, "currency" => "USD", "merchant" => "Synthetic store" }
    link = @lunchflow.lunchflow_accounts.create!(account_id: "lf-no-flag", name: "Synthetic", currency: "USD", raw_transactions_payload: [
      data, data.merge("id" => "off", "date" => "2025-05-03", "isPending" => "off"),
      data.merge("id" => "held", "date" => "2025-05-05", "isPending" => "1"),
      data.merge("id" => nil, "date" => "2025-05-06", "merchant" => "474836xxxxxx6879")
    ])
    AccountProvider.create!(provider: link, account: @account)
    summary = SyncStats::PostedActivity.new(@lunchflow.lunchflow_accounts, source: "lunchflow", start_date: nil, family: @account.family)
    dates = summary.dates_by_account.fetch(@account.id)
    imported = LunchflowEntry::Processor.new(data, lunchflow_account: link).process

    assert_not imported.entryable.pending?
    assert_equal "2025-05-04", dates["provider"]
    assert_equal "2025-05-04", dates["missing"]

    link.update!(raw_transactions_payload: link.raw_transactions_payload.drop(1))
    assert_equal "2025-05-03", summary.dates_by_account.fetch(@account.id)["provider"]
  end

  test "Lunch Flow checks each linked account independently in a bounded number of queries" do
    other = @account.family.accounts.create!(name: "Synthetic second", balance: 0, currency: "USD", accountable: Depository.new)
    [ @account, other ].each_with_index do |account, index|
      link = @lunchflow.lunchflow_accounts.create!(account_id: "lf-#{index}", name: "Synthetic", currency: "USD", raw_transactions_payload: [
        { id: "shared-id", date: "2025-05-04", isPending: false, amount: 10 },
        { id: "pending", date: "2025-05-05", isPending: true, amount: 10 },
        { id: "unknown", date: "2025-05-03", amount: 10 }
      ])
      AccountProvider.create!(provider: link, account: account)
    end
    create_transaction(account: @account, source: "lunchflow", date: "2025-05-04", external_id: "lunchflow_shared-id")

    queries = capture_sql_queries do
      dates = SyncStats::PostedActivity.new(@lunchflow.lunchflow_accounts, source: "lunchflow", start_date: nil, family: @lunchflow.family).dates_by_account.transform_values { |dates| dates.except("link_id", "missing_evidence") }
      assert_equal({ "provider" => "2025-05-04" }, dates.fetch(@account.id))
      assert_equal({ "provider" => "2025-05-04", "missing" => "2025-05-04" }, dates.fetch(other.id))
    end
    assert_operator queries.size, :<=, 6
  end

  test "the page rechecks only visible gaps, with account-scoped identities and bounded ledger queries" do
    other = @account.family.accounts.create!(name: "Synthetic second", balance: 0, currency: "USD", accountable: Depository.new)
    ident = "private-bank-booking-id"
    [ @account, other ].each_with_index do |account, index|
      link = @lunchflow.lunchflow_accounts.create!(account_id: "lf-check-#{index}", name: "Synthetic", currency: "USD",
        raw_transactions_payload: [ { id: ident, date: "2025-01-08", amount: 10 } ])
      AccountProvider.create!(provider: link, account: account)
    end
    summary = SyncStats::PostedActivity.new(@lunchflow.lunchflow_accounts, source: "lunchflow", start_date: nil, family: @account.family)
    observed = summary.dates_by_account
    assert_not_includes observed.to_json, ident
    create_transaction(account: @account, source: "lunchflow", external_id: "lunchflow_#{ident}", date: "2025-01-02", user_modified: true)
    current = { @lunchflow.id => { "posted_activity" => observed } }
    queries = capture_sql_queries { summary.prepare_for_display!(current, { @account.id => Date.new(2025, 1, 2), other.id => nil }, items: [ @lunchflow ]) }
    shown = current.fetch(@lunchflow.id).fetch("posted_activity")
    assert_nil shown.fetch(@account.id)["missing"]
    assert_equal "2025-01-08", shown.fetch(other.id)["missing"]
    assert_operator queries.size, :<=, 3

    # The second account is hidden, and the visible ledger has caught up. No
    # evidence or transaction history needs to be opened for this request.
    current = { @lunchflow.id => { "posted_activity" => observed } }
    queries = capture_sql_queries { summary.prepare_for_display!(current, { @account.id => Date.new(2025, 1, 8) }, items: [ @lunchflow ]) }
    assert_equal 1, queries.size
    assert_nil current.dig(@lunchflow.id, "posted_activity", @account.id, "missing")

    # A legacy date alone, corrupt ciphertext, or a token copied from another
    # active link still gives a provider observation, never a verified warning.
    [ nil, "unreadable", observed.fetch(other.id).fetch("missing_evidence") ].each do |evidence|
      dates = observed.fetch(@account.id).merge("missing_evidence" => evidence)
      current = { @lunchflow.id => { "posted_activity" => { @account.id => dates } } }
      summary.prepare_for_display!(current, { @account.id => nil }, items: [ @lunchflow ])
      assert_equal({ "provider" => "2025-01-08", "link_id" => dates["link_id"] }, current.dig(@lunchflow.id, "posted_activity", @account.id))
    end

    @lunchflow.update!(sync_start_date: Time.utc(2025, 1, 10, 12))
    current = { @lunchflow.id => { "posted_activity" => observed } }
    queries = capture_sql_queries { summary.prepare_for_display!(current, { @account.id => nil }, items: [ @lunchflow ]) }
    assert_equal 1, queries.size
    assert_equal "2025-01-08", current.dig(@lunchflow.id, "posted_activity", @account.id, "provider")
    assert_nil current.dig(@lunchflow.id, "posted_activity", @account.id, "missing")
  end

  private
    def bank_dates(start_date: nil)
      SyncStats::PostedActivity.new(@bank.enable_banking_accounts, source: "enable_banking", start_date: start_date, family: @bank.family).dates_by_account.transform_values { |dates| dates.except("link_id", "missing_evidence") }
    end

    def booking(id, date)
      { transaction_id: id, booking_date: date, transaction_amount: { amount: "12", currency: "USD" }, status: "BOOK" }
    end
end
