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
  # paging
  # ---------------------------------------------------------------------------

  test "fetches every page of an account's transactions" do
    _account, mercury_account = create_linked_account("acc_pages")
    use_paging_provider("acc_pages")
    MercuryItem::Importer.any_instance.stubs(:transactions_page_size).returns(2)
    expect_page("acc_pages", offset: 0, limit: 2, ids: %w[tx_1 tx_2])
    expect_page("acc_pages", offset: 2, limit: 2, ids: %w[tx_3 tx_4])
    expect_page("acc_pages", offset: 4, limit: 2, ids: %w[tx_5])

    result = run_import

    assert_equal 5, result[:transactions_imported]
    assert_equal %w[tx_1 tx_2 tx_3 tx_4 tx_5], mercury_account.reload.raw_transactions_payload.map { |tx| tx["id"] }
  end

  test "stores a transaction repeated across pages once" do
    _account, mercury_account = create_linked_account("acc_repeat")
    use_paging_provider("acc_repeat")
    MercuryItem::Importer.any_instance.stubs(:transactions_page_size).returns(2)
    expect_page("acc_repeat", offset: 0, limit: 2, ids: %w[tx_1 tx_2])
    expect_page("acc_repeat", offset: 2, limit: 2, ids: %w[tx_2])

    run_import

    assert_equal %w[tx_1 tx_2], mercury_account.reload.raw_transactions_payload.map { |tx| tx["id"] }
  end

  test "a full page followed by an empty one stops after the empty page" do
    _account, mercury_account = create_linked_account("acc_full")
    use_paging_provider("acc_full")
    MercuryItem::Importer.any_instance.stubs(:transactions_page_size).returns(2)
    expect_page("acc_full", offset: 0, limit: 2, ids: %w[tx_1 tx_2])
    expect_page("acc_full", offset: 2, limit: 2, ids: [])

    run_import

    assert_equal %w[tx_1 tx_2], mercury_account.reload.raw_transactions_payload.map { |tx| tx["id"] }
  end

  test "a short first page makes one request at the documented page size" do
    create_linked_account("acc_short")
    use_paging_provider("acc_short")
    expect_page("acc_short", offset: 0, limit: 1000, ids: %w[tx_1])

    assert_equal 1, run_import[:transactions_imported]
  end

  test "a failed later page leaves the stored transactions unchanged" do
    _account, mercury_account = create_linked_account("acc_fail", raw_transactions: [ tx_payload("tx_old") ])
    use_paging_provider("acc_fail")
    MercuryItem::Importer.any_instance.stubs(:transactions_page_size).returns(2)
    expect_page("acc_fail", offset: 0, limit: 2, ids: %w[tx_1 tx_2])
    @provider.expects(:get_account_transactions).with("acc_fail", has_entries(offset: 2, limit: 2))
             .raises(Provider::Mercury::MercuryError.new("Rate limited", :rate_limited))

    result = run_import

    assert_not result[:success]
    assert_equal 1, result[:transactions_failed]
    assert_equal %w[tx_old], mercury_account.reload.raw_transactions_payload.map { |tx| tx["id"] }
  end

  [ "<html>", { error: "temporary failure" }, { transactions: nil }, { transactions: {} } ].each do |page|
    test "rejects a malformed later page (#{page.inspect}) without storing earlier pages" do
      _account, mercury_account = create_linked_account("acc_bad_page", raw_transactions: [ tx_payload("tx_old") ])
      original_payload = mercury_account.reload.raw_transactions_payload
      use_paging_provider("acc_bad_page")
      MercuryItem::Importer.any_instance.stubs(:transactions_page_size).returns(2)
      expect_page("acc_bad_page", offset: 0, limit: 2, ids: %w[tx_1 tx_2])
      @provider.expects(:get_account_transactions).with("acc_bad_page", has_entries(offset: 2, limit: 2)).returns(page)

      result = run_import

      assert_not result[:success]
      assert_equal 1, result[:transactions_failed]
      assert_equal 0, result[:transactions_imported]
      assert_equal original_payload, mercury_account.reload.raw_transactions_payload
      entry = DebugLogEntry.where(account_provider: mercury_account.account_provider, category: "provider_sync_error").sole
      assert_equal 2, entry.metadata["offset"]
    end
  end

  test "paging stops at the page cap when every page is full of new transactions" do
    _account, mercury_account = create_linked_account("acc_runaway")
    use_paging_provider("acc_runaway")
    MercuryItem::Importer.any_instance.stubs(:transactions_page_size).returns(1)
    pages = (1..MercuryItem::Importer::MAX_TRANSACTION_PAGES).map { |page| { transactions: [ tx_payload("tx_#{page}") ] } }
    @provider.expects(:get_account_transactions).with("acc_runaway", anything)
             .times(MercuryItem::Importer::MAX_TRANSACTION_PAGES)
             .returns(*pages)

    assert_difference -> { DebugLogEntry.where(category: "provider_sync_warning").count }, 1 do
      assert_not run_import[:success]
    end
    assert_empty mercury_account.reload.raw_transactions_payload

    entry = DebugLogEntry.where(category: "provider_sync_warning").recent.first
    assert_equal [ "mercury", "warn", mercury_account.account_provider ], [ entry.provider_key, entry.level, entry.account_provider ]
    assert_equal(
      { "mercury_item_id" => @item.id, "account_id" => "acc_runaway", "pages" => MercuryItem::Importer::MAX_TRANSACTION_PAGES, "page_size" => 1 },
      entry.metadata
    )
  end

  test "an API that ignores the offset stops after two requests" do
    _account, mercury_account = create_linked_account("acc_no_offset")
    use_paging_provider("acc_no_offset")
    MercuryItem::Importer.any_instance.stubs(:transactions_page_size).returns(2)
    @provider.expects(:get_account_transactions).with("acc_no_offset", anything).twice
             .returns({ transactions: [ tx_payload("tx_1"), tx_payload("tx_2") ] })

    assert_difference -> { DebugLogEntry.where(category: "provider_sync_warning", source: MercuryItem::Importer.name).count }, 1 do
      assert_not run_import[:success]
    end

    warning = DebugLogEntry.where(category: "provider_sync_warning", source: MercuryItem::Importer.name).sole
    assert_equal "Stopped paging transactions: a full page repeated earlier ids; later transactions may not be fetched", warning.message
    assert_equal 2, warning.metadata["offset"]
    assert_empty mercury_account.reload.raw_transactions_payload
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

  test "clears requires_update once accounts and transactions are fetched again" do
    @item.update!(status: :requires_update)
    create_linked_account("acc_001")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_001", "Business Checking") ] })

    assert run_import[:success]

    assert @item.reload.good?
  end

  test "an older import keeps a newer authentication failure" do
    @item.update!(status: :requires_update, requires_update_at: 1.hour.ago)
    create_linked_account("acc_001")
    accounts = { accounts: [ account_payload("acc_001", "Business Checking") ] }
    @provider.stubs(:get_accounts).returns(accounts)

    rejecting_provider = mock
    rejecting_provider.stubs(:get_accounts).raises(
      Provider::Mercury::MercuryError.new("Unauthorized", :unauthorized)
    )
    newer_import = MercuryItem::Importer.new(MercuryItem.find(@item.id), mercury_provider: rejecting_provider)
    run_newer_import = -> { assert_raises(Provider::Mercury::MercuryError) { newer_import.import } }

    # The newer import is rejected while the older one is fetching transactions.
    older_provider = Object.new
    older_provider.define_singleton_method(:get_accounts) { accounts }
    older_provider.define_singleton_method(:get_account_transactions) do |*, **|
      run_newer_import.call
      { transactions: [] }
    end

    # Both imports share a microsecond, but only the stored rejection loses nanoseconds.
    started_at = Time.current.change(nsec: 123_456_789)
    Time.stubs(:current).returns(started_at)
    assert MercuryItem::Importer.new(@item, mercury_provider: older_provider).import[:success]
    assert @item.reload.requires_update?

    Time.stubs(:current).returns(started_at + 1.second)
    assert run_import[:success]
    assert @item.reload.good?
    assert_nil @item.requires_update_at
  end

  test "a rejection of a replaced token does not outlast an import with the new one" do
    @item.update!(status: :requires_update, requires_update_at: 1.hour.ago)
    create_linked_account("acc_001")
    accounts = { accounts: [ account_payload("acc_001", "Business Checking") ] }

    rejecting_provider = mock
    rejecting_provider.stubs(:get_accounts).raises(
      Provider::Mercury::MercuryError.new("Unauthorized", :unauthorized)
    )
    old_token_import = MercuryItem::Importer.new(MercuryItem.find(@item.id), mercury_provider: rejecting_provider)
    run_old_token_import = -> { assert_raises(Provider::Mercury::MercuryError) { old_token_import.import } }

    @item.update!(token: "new_tok")

    # The old token is rejected while the import with the new one is fetching transactions.
    new_token_provider = Object.new
    new_token_provider.define_singleton_method(:get_accounts) { accounts }
    new_token_provider.define_singleton_method(:get_account_transactions) do |*, **|
      run_old_token_import.call
      { transactions: [] }
    end

    assert MercuryItem::Importer.new(@item, mercury_provider: new_token_provider).import[:success]
    assert @item.reload.good?
    assert_nil @item.requires_update_at
  end

  test "a rejection from a superseded endpoint does not outlast an import at the current endpoint" do
    @item.update!(status: :requires_update, requires_update_at: 1.hour.ago)
    create_linked_account("acc_001")
    accounts = { accounts: [ account_payload("acc_001", "Business Checking") ] }

    rejecting_provider = mock
    rejecting_provider.stubs(:get_accounts).raises(
      Provider::Mercury::MercuryError.new("Unauthorized", :unauthorized)
    )
    old_endpoint_import = MercuryItem::Importer.new(MercuryItem.find(@item.id), mercury_provider: rejecting_provider)
    run_old_endpoint_import = -> { assert_raises(Provider::Mercury::MercuryError) { old_endpoint_import.import } }

    @item.update!(base_url: "https://api-sandbox.mercury.com/api/v1")

    # The old endpoint rejects while the import at the new one is fetching transactions.
    new_endpoint_provider = Object.new
    new_endpoint_provider.define_singleton_method(:get_accounts) { accounts }
    new_endpoint_provider.define_singleton_method(:get_account_transactions) do |*, **|
      run_old_endpoint_import.call
      { transactions: [] }
    end

    assert MercuryItem::Importer.new(@item, mercury_provider: new_endpoint_provider).import[:success]
    assert @item.reload.good?
    assert_nil @item.requires_update_at
  end

  test "a successful fetch with a replaced token keeps requires_update" do
    @item.update!(status: :requires_update, requires_update_at: 1.hour.ago)
    create_linked_account("acc_001")
    accounts = { accounts: [ account_payload("acc_001", "Business Checking") ] }
    item_id = @item.id

    # The user replaces the token while the import with the old one is fetching transactions.
    old_token_provider = Object.new
    old_token_provider.define_singleton_method(:get_accounts) { accounts }
    old_token_provider.define_singleton_method(:get_account_transactions) do |*, **|
      MercuryItem.find(item_id).update!(token: "new_tok")
      { transactions: [] }
    end

    assert MercuryItem::Importer.new(@item, mercury_provider: old_token_provider).import[:success]
    assert @item.reload.requires_update?
    assert_not_nil @item.requires_update_at
  end

  test "clears a rejection recorded after the item was loaded but before the import started" do
    create_linked_account("acc_001")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_001", "Business Checking") ] })
    loaded_item = MercuryItem.find(@item.id)

    # An overlapping import records a rejection between the load and this import's start.
    @item.update!(status: :requires_update, requires_update_at: 1.minute.ago)

    assert MercuryItem::Importer.new(loaded_item, mercury_provider: @provider).import[:success]
    assert @item.reload.good?
    assert_nil @item.requires_update_at
  end

  test "keeps requires_update when the endpoint is replaced during a successful import" do
    @item.update!(status: :requires_update, requires_update_at: 1.hour.ago)
    create_linked_account("acc_001")
    accounts = { accounts: [ account_payload("acc_001", "Business Checking") ] }
    item = @item

    old_endpoint_provider = Object.new
    old_endpoint_provider.define_singleton_method(:get_accounts) { accounts }
    old_endpoint_provider.define_singleton_method(:get_account_transactions) do |*, **|
      MercuryItem.find(item.id).update!(base_url: "https://api-sandbox.mercury.com/api/v1")
      { transactions: [] }
    end

    assert MercuryItem::Importer.new(@item, mercury_provider: old_endpoint_provider).import[:success]
    assert @item.reload.requires_update?
  end

  test "defers clearing before migration and records a rejection after the column appears" do
    @item.update!(status: :requires_update)
    connection = MercuryItem.connection
    connection.remove_column :mercury_items, :requires_update_at
    MercuryItem.reset_column_information
    stale_item = MercuryItem.find(@item.id)
    assert_not stale_item.has_attribute?(:requires_update_at)

    assert_no_difference -> { status_write_failures.count } do
      assert MercuryItem::Importer.new(stale_item, mercury_provider: @provider).import[:success]
    end
    assert stale_item.reload.requires_update?
    stale_item.update!(status: :good)

    # The migration finishes after the worker cached the columns.
    connection.add_column :mercury_items, :requires_update_at, :datetime

    rejecting_provider = mock
    rejecting_provider.stubs(:get_accounts).raises(
      Provider::Mercury::MercuryError.new("Unauthorized", :unauthorized)
    )

    assert_no_difference -> { status_write_failures.count } do
      assert_raises(Provider::Mercury::MercuryError) do
        MercuryItem::Importer.new(stale_item, mercury_provider: rejecting_provider).import
      end
    end

    assert stale_item.requires_update?
    item = MercuryItem.find(@item.id)
    assert item.requires_update?
    assert_not_nil item.requires_update_at
  ensure
    MercuryItem.reset_column_information
  end

  test "clears requires_update when the accounts snapshot failed to save" do
    @item.update!(status: :requires_update, requires_update_at: 1.hour.ago)
    create_linked_account("acc_001")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_001", "Business Checking") ] })

    # The snapshot is assigned before the write fails, leaving the item with unsaved changes.
    @item.define_singleton_method(:upsert_mercury_snapshot!) do |snapshot|
      assign_attributes(raw_payload: snapshot)
      raise ActiveRecord::ConnectionNotEstablished, "connection lost"
    end

    assert run_import[:success]
    assert @item.reload.good?
    assert_nil @item.requires_update_at
  end

  test "captures a failed requires_update write in the debug log" do
    @provider.stubs(:get_accounts).raises(
      Provider::Mercury::MercuryError.new("Unauthorized", :unauthorized)
    )
    MercuryItem.any_instance.stubs(:update!).raises(ActiveRecord::StatementInvalid, "write failed")

    assert_difference -> { status_write_failures.count }, 1 do
      assert_raises(Provider::Mercury::MercuryError) { run_import }
    end

    entry = status_write_failures.last
    assert_equal @family, entry.family
    assert_equal @item.id, entry.metadata["mercury_item_id"]
    assert_equal "requires_update", entry.metadata["status"]
  end

  test "captures a failed requires_update clear in the debug log" do
    @item.update!(status: :requires_update, requires_update_at: 1.hour.ago)
    create_linked_account("acc_001")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_001", "Business Checking") ] })
    MercuryItem.any_instance.stubs(:update!).raises(ActiveRecord::StatementInvalid, "write failed")

    assert_difference -> { status_write_failures.count }, 1 do
      assert run_import[:success]
    end

    entry = status_write_failures.last
    assert_equal @family, entry.family
    assert_equal @item.id, entry.metadata["mercury_item_id"]
    assert_equal "good", entry.metadata["status"]
    assert @item.reload.requires_update?
  end

  test "keeps requires_update when the accounts fetch fails without an auth error" do
    @item.update!(status: :requires_update)
    @provider.stubs(:get_accounts).raises(
      Provider::Mercury::MercuryError.new("Rate limited", :rate_limited)
    )

    assert_not run_import[:success]

    assert @item.reload.requires_update?
  end

  test "marks requires_update when a transaction fetch is forbidden" do
    create_linked_account("acc_001")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_001", "Business Checking") ] })
    @provider.stubs(:get_account_transactions).raises(
      Provider::Mercury::MercuryError.new("Forbidden", :access_forbidden)
    )

    assert_not run_import[:success]

    assert @item.reload.requires_update?
  end

  test "keeps requires_update after a forbidden transaction fetch until one succeeds" do
    create_linked_account("acc_001")
    @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("acc_001", "Business Checking") ] })
    @provider.stubs(:get_account_transactions)
             .raises(Provider::Mercury::MercuryError.new("Forbidden", :access_forbidden))
             .then.raises(Provider::Mercury::MercuryError.new("Timed out", :request_failed))
             .then.returns({ transactions: [] })

    assert_not run_import[:success]
    assert @item.reload.requires_update?

    assert_not run_import[:success]
    assert @item.reload.requires_update?

    assert run_import[:success]
    assert @item.reload.good?
  end

  test "discovers credit account from /credit via HTTP without calling get_account" do
    real_provider = Provider::Mercury.new("tok", base_url: "https://api-sandbox.mercury.com/api/v1")

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 200, body: { accounts: [] }.to_json)
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(
        status: 200,
        body: {
          creditAccounts: [
            { id: "cred_001", status: "active", currentBalance: -420.5, availableBalance: -420.5 }
          ]
        }.to_json
      )
    single_account_req = stub_request(:get, "https://api-sandbox.mercury.com/api/v1/account/cred_001")
      .to_return(status: 404, body: "{}")

    result = MercuryItem::Importer.new(@item, mercury_provider: real_provider).import

    assert result[:success]
    assert_equal 1, result[:accounts_created]
    assert_not_requested single_account_req

    acct = @item.mercury_accounts.find_by!(account_id: "cred_001")
    assert_equal "Mercury Credit", acct.name
    assert_equal "credit", acct.institution_metadata["account_kind"]
    assert_in_delta(-420.5, acct.current_balance, 0.01)
  end

  test "syncs linked credit card transactions without calling get_account" do
    real_provider = Provider::Mercury.new("tok", base_url: "https://api-sandbox.mercury.com/api/v1")
    account = @family.accounts.create!(
      name: "Mercury Credit", balance: 0, currency: "USD",
      accountable: CreditCard.new
    )
    mercury_account = @item.mercury_accounts.create!(
      name: "Mercury Credit", account_id: "cred_linked", currency: "USD", current_balance: 0
    )
    AccountProvider.create!(provider: mercury_account, account: account)

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 200, body: { accounts: [] }.to_json)
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(
        status: 200,
        body: {
          creditAccounts: [
            { id: "cred_linked", status: "active", currentBalance: -125.0, availableBalance: -125.0 }
          ]
        }.to_json
      )
    stub_request(:get, %r{\Ahttps://api-sandbox\.mercury\.com/api/v1/account/cred_linked/transactions})
      .to_return(
        status: 200,
        body: {
          transactions: [
            {
              id: "cc_tx_1",
              amount: -125.0,
              status: "sent",
              kind: "creditCardTransaction",
              counterpartyName: "AWS",
              postedAt: Date.current.iso8601,
              createdAt: Date.current.iso8601
            }
          ]
        }.to_json
      )
    single_account_req = stub_request(:get, "https://api-sandbox.mercury.com/api/v1/account/cred_linked")
      .to_return(status: 404, body: "{}")

    result = MercuryItem::Importer.new(@item, mercury_provider: real_provider).import

    assert result[:success]
    assert_equal 1, result[:accounts_updated]
    assert_equal 1, result[:transactions_imported]
    assert_not_requested single_account_req
    assert_in_delta(-125.0, mercury_account.reload.current_balance, 0.01)
    assert_equal 1, mercury_account.raw_transactions_payload.size
  end

  test "does not create DebugLogEntry rows when /credit returns expected 403 or 404 across repeated syncs" do
    [ 403, 404 ].each do |status|
      real_provider = Provider::Mercury.new("tok", base_url: "https://api-sandbox.mercury.com/api/v1")

      stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
        .to_return(status: 200, body: { accounts: [ account_payload("dep_only", "Checking") ] }.to_json)
      stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
        .to_return(status: status, body: { errors: { message: "Unavailable" } }.to_json)

      assert_no_difference -> { DebugLogEntry.where(provider_key: "mercury", category: "provider_sync").count } do
        2.times do
          result = MercuryItem::Importer.new(@item, mercury_provider: real_provider).import
          assert result[:success]
        end
      end
    end
  end

  test "captures warn DebugLogEntry when /credit returns unexpected 500 during depository sync" do
    real_provider = Provider::Mercury.new("tok", base_url: "https://api-sandbox.mercury.com/api/v1")

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 200, body: { accounts: [ account_payload("dep_only", "Checking") ] }.to_json)
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(status: 500, body: { errors: { message: "Internal Server Error" } }.to_json)

    assert_difference -> { DebugLogEntry.where(provider_key: "mercury", category: "provider_sync", level: "warn").count }, 1 do
      result = MercuryItem::Importer.new(@item, mercury_provider: real_provider).import
      assert result[:success]
      assert_equal 1, result[:accounts_created]
    end
  end

  test "marks sync partial when /credit returns 500 for an item with a linked CreditCard" do
    real_provider = Provider::Mercury.new("tok", base_url: "https://api-sandbox.mercury.com/api/v1")
    _dep_account, dep_ma = create_linked_account("dep_ok")
    cred_account = @family.accounts.create!(
      name: "Mercury Credit", balance: 100.0, currency: "USD", accountable: CreditCard.new
    )
    cred_ma = @item.mercury_accounts.create!(
      name: "Mercury Credit", account_id: "cred_partial", currency: "USD", current_balance: -100.0
    )
    AccountProvider.create!(provider: cred_ma, account: cred_account)

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 200, body: { accounts: [ account_payload("dep_ok", "Checking", balance: 2_500.0) ] }.to_json)
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(status: 500, body: { errors: { message: "Internal Server Error" } }.to_json)
    stub_request(:get, %r{\Ahttps://api-sandbox\.mercury\.com/api/v1/account/dep_ok/transactions})
      .to_return(status: 200, body: { transactions: [ tx_payload("dep_tx_1") ] }.to_json)
    stub_request(:get, %r{\Ahttps://api-sandbox\.mercury\.com/api/v1/account/cred_partial/transactions})
      .to_return(status: 200, body: { transactions: [ tx_payload("cred_tx_1") ] }.to_json)

    result = MercuryItem::Importer.new(@item, mercury_provider: real_provider).import

    assert_not result[:success]
    assert_equal 1, result[:accounts_updated]
    assert_equal 1, result[:accounts_failed]
    assert_equal 2, result[:transactions_imported]
    assert_in_delta 2_500.0, dep_ma.reload.current_balance, 0.01
    assert_in_delta(-100.0, cred_ma.reload.current_balance, 0.01)
  end

  private

    def run_import
      MercuryItem::Importer.new(@item, mercury_provider: @provider).import
    end

    def status_write_failures
      DebugLogEntry.where(provider_key: "mercury", level: "error")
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

    # A provider without the setup's catch-all transactions stub, so a request
    # no test expects fails it.
    def use_paging_provider(account_id)
      @provider = mock("mercury_provider")
      @provider.stubs(:get_accounts).returns({ accounts: [ account_payload(account_id, "Checking") ] })
    end

    def expect_page(account_id, offset:, limit:, ids:)
      @provider.expects(:get_account_transactions)
               .with(account_id, has_entries(offset: offset, limit: limit))
               .returns({ transactions: ids.map { |id| tx_payload(id) } })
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

  public

    %i[access_forbidden not_found].each do |error_type|
      test "marks sync partial when /credit returns #{error_type} for a previously linked credit card" do
        _checking_acc, _checking_ma = create_linked_account("chk_1")
        card_acc = @family.accounts.create!(
          name: "Mercury Credit", balance: 250.0, currency: "USD", accountable: CreditCard.new
        )
        card_ma = @item.mercury_accounts.create!(
          name: "Mercury Credit", account_id: "cred_1", currency: "USD",
          current_balance: -250.0, raw_payload: { id: "cred_1", name: "Mercury Credit", kind: "credit", type: "credit" }
        )
        AccountProvider.create!(provider: card_ma, account: card_acc)

        @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("chk_1", "Checking", balance: 1_200.0) ] })
        @provider.stubs(:last_credit_error).returns({ error_type: error_type, message: "Credit unavailable" })
        @provider.stubs(:get_account_transactions).returns({ transactions: [] })

        result = nil
        assert_difference -> { DebugLogEntry.where(provider_key: "mercury", category: "provider_sync", level: "warn").count }, 1 do
          result = run_import
        end
        assert_equal 1, result[:accounts_failed]
        assert_equal(-250.0, card_ma.reload.current_balance)

        entry = DebugLogEntry.where(provider_key: "mercury", category: "provider_sync", level: "warn").recent.first
        assert_equal error_type.to_s, entry.metadata["error_type"]
        assert_equal "/credit", entry.metadata["endpoint"]
      end

      test "keeps depository-only sync healthy when /credit returns #{error_type}" do
        _checking_acc, checking_ma = create_linked_account("chk_1")

        @provider.stubs(:get_accounts).returns({ accounts: [ account_payload("chk_1", "Checking", balance: 1_200.0) ] })
        @provider.stubs(:last_credit_error).returns({ error_type: error_type, message: "Credit unavailable" })
        @provider.stubs(:get_account_transactions).returns({ transactions: [] })

        result = nil
        assert_no_difference -> { DebugLogEntry.where(provider_key: "mercury", category: "provider_sync").count } do
          result = run_import
        end
        assert_equal 0, result[:accounts_failed]
        assert_equal 1_200.0, checking_ma.reload.current_balance
      end
    end
end
