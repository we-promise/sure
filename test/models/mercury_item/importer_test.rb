# frozen_string_literal: true

require "test_helper"

class MercuryItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item   = MercuryItem.create!(family: @family, name: "Mercury", token: "tok")
    @provider = mock
    @provider.stubs(:get_accounts).returns({ accounts: [] })
    @provider.stubs(:get_account_transactions).returns({ transactions: [] })
  end

  # ---------------------------------------------------------------------------
  # account discovery
  # ---------------------------------------------------------------------------

  test "creates unlinked mercury_account records for newly discovered accounts" do
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_001", "Business Checking") ] })

    assert_difference "@item.mercury_accounts.count", 1 do
      run_import
    end

    acct = @item.mercury_accounts.find_by(account_id: "acc_001")
    assert acct
    assert_equal "Business Checking", acct.name
    assert_equal "USD", acct.currency
  end

  test "does not duplicate existing unlinked account records on re-import" do
    @item.mercury_accounts.create!(name: "Existing", account_id: "acc_001", currency: "USD")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_001", "Business Checking") ] })

    assert_no_difference "@item.mercury_accounts.count" do
      run_import
    end
  end

  test "updates current_balance on linked accounts" do
    account, mercury_account = create_linked_account("acc_balance")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_balance", "Checking", balance: 5_000.0) ] })
    @provider.stubs(:get_account_transactions).with("acc_balance", anything).returns({ transactions: [] })

    run_import

    assert_in_delta 5_000.0, mercury_account.reload.current_balance, 0.01
  end

  # ---------------------------------------------------------------------------
  # transaction deduplication
  # ---------------------------------------------------------------------------

  test "appends new transactions and skips duplicate ids" do
    _account, mercury_account = create_linked_account("acc_dedup",
      raw_transactions: [ tx_payload("tx_old") ])

    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_dedup", "Checking") ] })
    @provider.stubs(:get_account_transactions).with("acc_dedup", anything).returns({
      transactions: [ tx_payload("tx_old"), tx_payload("tx_new") ]
    })

    run_import

    ids = mercury_account.reload.raw_transactions_payload.map { |tx| tx["id"] }
    assert_includes ids, "tx_old"
    assert_includes ids, "tx_new"
    assert_equal 2, ids.uniq.size
  end

  # ---------------------------------------------------------------------------
  # pagination
  # ---------------------------------------------------------------------------

  test "fetches every page of transactions for an account" do
    _account, mercury_account = create_linked_account("acc_paged")
    page_size = MercuryItem::Importer::TRANSACTIONS_PAGE_SIZE
    first_page = Array.new(page_size) { |i| tx_payload("tx_#{i}") }
    last_page = [ tx_payload("tx_last_1"), tx_payload("tx_last_2") ]

    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_paged", "Checking") ] })
    @provider.expects(:get_account_transactions)
             .with("acc_paged", has_entries(offset: 0, limit: page_size))
             .returns({ transactions: first_page, total: page_size + 2 })
    @provider.expects(:get_account_transactions)
             .with("acc_paged", has_entries(offset: page_size, limit: page_size))
             .returns({ transactions: last_page, total: page_size + 2 })

    result = run_import

    assert_equal page_size + 2, result[:transactions_imported]
    assert_equal page_size + 2, mercury_account.reload.raw_transactions_payload.size
  end

  test "a failure on the second transaction page does not advance the sync timestamp" do
    create_linked_account("acc_paged")
    previous_sync = @item.syncs.create!(status: :completed, completed_at: 10.days.ago)
    sync = @item.syncs.create!
    page_size = MercuryItem::Importer::TRANSACTIONS_PAGE_SIZE
    first_page = Array.new(page_size) { |i| tx_payload("tx_#{i}") }

    @item.stubs(:mercury_provider).returns(@provider)
    @item.stubs(:schedule_account_syncs)
    @provider.expects(:get_account_transactions)
             .with("acc_paged", has_entries(offset: 0, limit: page_size))
             .returns({ transactions: first_page })
    @provider.expects(:get_account_transactions)
             .with("acc_paged", has_entries(offset: page_size, limit: page_size))
             .raises(Provider::Mercury::MercuryError.new("Second page unavailable"))

    sync.perform

    assert_equal previous_sync.reload.completed_at, @item.reload.last_synced_at
    assert_predicate sync.reload, :failed?
  end

  test "fails the import and logs an account warning when the page cap is reached" do
    _account, mercury_account = create_linked_account("acc_capped")
    page_size = MercuryItem::Importer::TRANSACTIONS_PAGE_SIZE
    full_page = Array.new(page_size) { |i| tx_payload("tx_#{i}") }

    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_capped", "Checking") ] })
    @provider.expects(:get_account_transactions)
             .times(MercuryItem::Importer::MAX_TRANSACTION_PAGES)
             .returns({ transactions: full_page })

    result = run_import

    assert_equal false, result[:success]
    assert_equal 1, result[:transactions_failed]
    assert_equal 0, result[:transactions_imported]
    assert_empty mercury_account.reload.raw_transactions_payload

    entry = DebugLogEntry.where(level: "warn", provider_key: "mercury").last
    assert_not_nil entry
    assert_equal mercury_account.account_provider.id, entry.account_provider_id
  end

  test "requests a single page when the first one is not full" do
    _account, mercury_account = create_linked_account("acc_short")

    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_short", "Checking") ] })
    @provider.expects(:get_account_transactions)
             .with("acc_short", has_entries(offset: 0))
             .once
             .returns({ transactions: [ tx_payload("tx_only") ], total: 1 })

    run_import

    assert_equal [ "tx_only" ], mercury_account.reload.raw_transactions_payload.map { |tx| tx["id"] }
  end

  # ---------------------------------------------------------------------------
  # sync window
  # ---------------------------------------------------------------------------

  test "uses 90-day window for account with no stored transactions" do
    create_linked_account("acc_first")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_first", "Checking") ] })

    captured_start = nil
    @provider.stubs(:get_account_transactions).with do |_id, opts|
      captured_start = opts[:start_date]
      true
    end.returns({ transactions: [] })

    run_import

    assert_not_nil captured_start
    assert captured_start >= 91.days.ago.to_date,
           "first-sync start date must be within 90 days"
  end

  test "uses last_synced_at minus 7 days when account has existing transactions" do
    ten_days_ago = 10.days.ago
    _account, mercury_account = create_linked_account("acc_resync",
      raw_transactions: [ tx_payload("existing_tx") ])

    @item.stubs(:last_synced_at).returns(ten_days_ago)
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_resync", "Checking") ] })

    captured_start = nil
    @provider.stubs(:get_account_transactions).with do |_id, opts|
      captured_start = opts[:start_date]
      true
    end.returns({ transactions: [] })

    run_import

    expected = (ten_days_ago - 7.days).to_date
    assert_equal expected, captured_start.to_date
  end

  # ---------------------------------------------------------------------------
  # auth error handling
  # ---------------------------------------------------------------------------

  test "marks item requires_update and raises on 401 from Mercury API" do
    @provider.stubs(:get_accounts).raises(
      Provider::Mercury::MercuryError.new("Unauthorized", :unauthorized)
    )

    assert_raises(Provider::Mercury::MercuryError) { run_import }

    assert @item.reload.requires_update?
  end

  private

    def run_import
      MercuryItem::Importer.new(@item, mercury_provider: @provider).import
    end

    def create_linked_account(account_id, raw_transactions: [])
      account = @family.accounts.create!(
        name: account_id, balance: 0, currency: "USD",
        accountable: Depository.new(subtype: "checking")
      )
      mercury_account = @item.mercury_accounts.create!(
        name: account_id, account_id: account_id, currency: "USD",
        current_balance: 0, raw_transactions_payload: raw_transactions
      )
      AccountProvider.create!(provider: mercury_account, account: account)
      [ account, mercury_account ]
    end

    def account_payload(id, name, balance: 1_000.0)
      { id: id, name: name, nickname: nil, legalBusinessName: nil,
        currentBalance: balance, availableBalance: balance,
        status: "active", type: "checking", kind: "checking" }
    end

    def tx_payload(id, amount: 50.0, status: "sent")
      { "id" => id, "amount" => amount, "status" => status,
        "bankDescription" => "Test", "createdAt" => "2024-06-01T00:00:00Z",
        "postedAt" => "2024-06-01T00:00:00Z" }
    end
end
