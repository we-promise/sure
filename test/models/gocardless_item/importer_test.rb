require "test_helper"

# The snapshot dedup key. The generated default looked for :id/:date/:amount/:description,
# none of which GoCardless sends, so every transaction hashed to the same key and a whole
# statement collapsed to one row: 459 real transactions stored as 1. It fails silently,
# reporting a successful sync with almost no data.
class GocardlessItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @importer = GocardlessItem::Importer.allocate
  end

  def key(attrs)
    @importer.send(:transaction_key, attrs.with_indifferent_access)
  end

  def txn(id: nil, amount: "-10.00", date: "2026-08-15", desc: "TESCO")
    {
      "transactionId" => id,
      "bookingDate" => date,
      "transactionAmount" => { "amount" => amount, "currency" => "GBP" },
      "remittanceInformationUnstructured" => desc
    }.compact
  end

  test "keys on the bank transaction id when present" do
    assert_equal "abc123", key(txn(id: "abc123"))
  end

  test "distinct transactions without ids do not collide" do
    a = key(txn(amount: "-10.00", desc: "TESCO"))
    b = key(txn(amount: "-20.00", desc: "TESCO"))
    c = key(txn(amount: "-10.00", desc: "SAINSBURYS"))

    assert_equal 3, [ a, b, c ].uniq.size, "different transactions must not share a key"
  end

  test "the same transaction keys identically so re-syncing does not duplicate" do
    assert_equal key(txn(id: "abc123")), key(txn(id: "abc123"))
  end

  test "falls back to internalTransactionId before the composite" do
    t = txn.merge("internalTransactionId" => "internal-1")

    assert_equal "internal-1", key(t)
  end

  test "merging a fetch into an existing snapshot keeps every distinct transaction" do
    existing = [ txn(id: "a"), txn(id: "b") ].map(&:with_indifferent_access)
    fetched = [ txn(id: "b"), txn(id: "c") ].map(&:with_indifferent_access)

    merged = @importer.send(:merge_transactions, existing, fetched)

    assert_equal 3, merged.size, "expected a, b, c with b de-duplicated"
  end

  test "same-day same-amount transactions with different counterparties do not collide" do
    base = { "bookingDate" => "2026-08-15", "transactionAmount" => { "amount" => "-5.00", "currency" => "GBP" } }

    assert_not_equal key(base.merge("creditorName" => "Alice")), key(base.merge("creditorName" => "Bob"))
    assert_not_equal key(base.merge("remittanceInformationUnstructuredArray" => [ "Rent", "May" ])),
                     key(base.merge("remittanceInformationUnstructuredArray" => [ "Rent", "June" ]))
  end

  test "a pending hold the bank stops returning is dropped from the snapshot" do
    held = txn(id: "hold").merge("pending" => true, "bookingDate" => Date.current.iso8601)
    booked = txn(id: "booked").merge("pending" => false, "bookingDate" => Date.current.iso8601)
    old_hold = txn(id: "old-hold").merge("pending" => true, "bookingDate" => 200.days.ago.to_date.iso8601)

    still_held = txn(id: "still-held").merge("pending" => true, "bookingDate" => Date.current.iso8601)

    merged = @importer.send(:merge_transactions, [ held, booked, old_hold, still_held ].map(&:with_indifferent_access), [ still_held ])

    # The old hold posted or was cancelled long ago; keeping it duplicated its posted copy.
    assert_equal %w[booked still-held], merged.map { |t| t["transactionId"] }.sort
  end

  test "a failed transaction fetch fails the import and is captured" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-3")
    account = item.gocardless_accounts.create!(name: "Current", currency: "GBP", gocardless_account_id: "acc-1")
    account.ensure_account_provider!(item.family.accounts.create!(name: "Linked", balance: 0, currency: "GBP", accountable: Depository.new))
    provider = mock("GoCardless")
    provider.stubs(:get_requisition).returns(status: "LN", accounts: [])
    provider.expects(:get_account_transactions).raises(Provider::Gocardless::GocardlessError.new("Server error", :fetch_failed))

    assert_difference -> { DebugLogEntry.where(provider_key: "gocardless").count }, 1 do
      result = GocardlessItem::Importer.new(item, gocardless_provider: provider).import
      assert_not result[:success]
      assert_equal 1, result[:transactions_failed]
    end
  end

  test "a rate-limited reissued account keeps the old record" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-4")
    account = item.gocardless_accounts.create!(name: "Current", currency: "GBP", gocardless_account_id: "old-id",
                                               raw_payload: { iban: "GB33BUKB20201555555555" }) # pipelock:ignore IBAN
    provider = mock("GoCardless")
    provider.stubs(:get_requisition).returns(status: "LN", accounts: [ "new-id" ])
    provider.stubs(:get_account).raises(Provider::Gocardless::GocardlessError.new("Rate limited", :rate_limited, retry_after: 60))

    GocardlessItem::Importer.new(item, gocardless_provider: provider).send(:import_accounts, item.gocardless_credentials)

    assert_equal "old-id", account.reload.gocardless_account_id
  end

  test "an account fetch error does not prune an account still in the requisition" do
    family = families(:empty)
    item = family.gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-1")
    account = item.gocardless_accounts.create!(name: "Existing account", currency: "GBP", gocardless_account_id: "account-1")
    provider = mock("GoCardless")
    provider.expects(:get_requisition).returns(status: "LN", accounts: [ "account-1", "account-2" ])
    importer = GocardlessItem::Importer.new(item, gocardless_provider: provider)
    importer.expects(:import_account).with("account-1", anything).raises(Provider::Gocardless::GocardlessError.new("Unavailable", :fetch_failed))
    importer.expects(:import_account).with("account-2", anything).returns(nil)

    importer.send(:import_accounts, item.gocardless_credentials)

    assert GocardlessAccount.exists?(account.id)
  end

  test "a reissued account id moves onto the existing account instead of pruning it" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-2")
    account = item.gocardless_accounts.create!(name: "Current", currency: "GBP", gocardless_account_id: "old-id",
                                               raw_payload: { iban: "GB33BUKB20201555555555" }) # pipelock:ignore IBAN
    provider = mock("GoCardless")
    provider.stubs(:get_requisition).returns(status: "LN", accounts: [ "new-id" ])
    provider.stubs(:get_account).returns(iban: "GB33BUKB20201555555555", status: "READY") # pipelock:ignore IBAN
    provider.stubs(:get_account_details).returns(account: { currency: "GBP", name: "Current" })
    provider.stubs(:get_account_balances).returns(balances: [])

    GocardlessItem::Importer.new(item, gocardless_provider: provider).send(:import_accounts, item.gocardless_credentials)

    assert_equal "new-id", account.reload.gocardless_account_id
    assert_equal 1, item.gocardless_accounts.count
  end

  test "an expired requisition marks the item for reconnection" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-1")
    provider = mock("GoCardless")
    provider.stubs(:get_requisition).returns(status: "EX", accounts: [ "account-1" ])

    assert_raises(Provider::Gocardless::AuthenticationError) do
      GocardlessItem::Importer.new(item, gocardless_provider: provider).send(:import_accounts, item.gocardless_credentials)
    end
    assert item.reload.requires_update?
    assert item.needs_reconnect?
  end

  test "the first fetch asks for the agreement's full history, for unlinked accounts too" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key",
                                                     requisition_id: "requisition-5", max_historical_days: 730)
    provider = account_provider_stub("acc-1")
    provider.expects(:get_account_transactions)
            .with(account_id: "acc-1", date_from: 730.days.ago.to_date, date_to: Date.current)
            .returns(transactions: { booked: [ txn(id: "t1") ], pending: [] })

    GocardlessItem::Importer.new(item, gocardless_provider: provider).import

    account = item.gocardless_accounts.find_by!(account_id: "acc-1")
    assert_nil account.account_provider, "rows wait in the snapshot until setup links the account"
    assert_equal [ "t1" ], account.raw_transactions_payload.map { |t| t["transactionId"] }
  end

  test "later fetches overlap the last sync and never ask for more than 90 days" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key",
                                                     requisition_id: "requisition-6", max_historical_days: 730)
    account = item.gocardless_accounts.create!(name: "Current", currency: "GBP", account_id: "acc-1", raw_transactions_payload: [])
    importer = GocardlessItem::Importer.new(item, gocardless_provider: nil)

    item.stubs(:last_synced_at).returns(3.days.ago)
    assert_equal 10.days.ago.to_date, importer.send(:calculate_transaction_start_date, account)

    item.stubs(:last_synced_at).returns(200.days.ago)
    assert_equal 90.days.ago.to_date, importer.send(:calculate_transaction_start_date, account)
  end

  test "an unlinked account already fetched is not fetched again" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-7")
    item.gocardless_accounts.create!(name: "Current", currency: "GBP", account_id: "acc-1",
                                     raw_payload: { details: { currency: "GBP", name: "Current" } }, raw_transactions_payload: [])
    provider = account_provider_stub("acc-1")
    provider.expects(:get_account_details).never
    provider.expects(:get_account_transactions).never

    GocardlessItem::Importer.new(item, gocardless_provider: provider).import
  end

  test "account details are fetched only for a new account" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-8")
    provider = account_provider_stub("acc-1")
    provider.expects(:get_account_details).once.returns(account: { currency: "GBP", name: "Current" })
    provider.stubs(:get_account_transactions).returns(transactions: { booked: [], pending: [] })
    importer = GocardlessItem::Importer.new(item, gocardless_provider: provider)

    2.times { importer.send(:import_accounts, item.gocardless_credentials) }

    assert_equal "Current", item.gocardless_accounts.find_by!(account_id: "acc-1").name
  end

  test "a rate-limited account makes no further calls in the same sync" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-9")
    provider = mock("GoCardless")
    provider.stubs(:get_requisition).returns(status: "LN", accounts: [ "acc-1" ])
    provider.stubs(:get_account).raises(Provider::Gocardless::GocardlessError.new("Rate limited", :rate_limited, retry_after: 3600))
    item.gocardless_accounts.create!(name: "Current", currency: "GBP", account_id: "acc-1")
    provider.expects(:get_account_transactions).never

    result = GocardlessItem::Importer.new(item, gocardless_provider: provider).import

    assert_equal 3600, result[:stats]["rate_limit_reset_seconds"]
  end

  test "the same bank account can be connected by two families" do
    families(:empty).gocardless_items.create!(name: "A", secret_id: "id", secret_key: "key", requisition_id: "req-a")
                    .gocardless_accounts.create!(name: "Current", currency: "GBP", account_id: "shared-id")
    other = families(:dylan_family).gocardless_items.create!(name: "B", secret_id: "id", secret_key: "key", requisition_id: "req-b")

    assert_nothing_raised { other.gocardless_accounts.create!(name: "Current", currency: "GBP", account_id: "shared-id") }
  end

  test "a reissue matches IBAN and currency, so a multi-currency pocket keeps its own history" do
    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-10")
    iban = "GB33BUKB20201555555555" # pipelock:ignore IBAN
    eur = item.gocardless_accounts.create!(name: "EUR", currency: "EUR", account_id: "old-eur", raw_payload: { iban: iban })
    gbp = item.gocardless_accounts.create!(name: "GBP", currency: "GBP", account_id: "old-gbp", raw_payload: { iban: iban })
    provider = mock("GoCardless")
    provider.stubs(:get_requisition).returns(status: "LN", accounts: [ "new-gbp" ])
    provider.stubs(:get_account).returns(iban: iban, status: "READY")
    provider.stubs(:get_account_details).returns(account: { currency: "GBP", name: "GBP" })
    provider.stubs(:get_account_balances).returns(balances: [])

    GocardlessItem::Importer.new(item, gocardless_provider: provider).send(:import_accounts, item.gocardless_credentials)

    assert_equal "new-gbp", gbp.reload.account_id
    assert_not GocardlessAccount.exists?(eur.id), "the EUR pocket left the requisition and is pruned, not merged"
  end

  test "account payloads are encrypted at rest" do
    skip "encryption not configured" unless GocardlessAccount.encryption_ready?

    item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key")
    account = item.gocardless_accounts.create!(name: "Current", currency: "GBP", account_id: "acc-1",
                                               raw_payload: { iban: "GB33BUKB20201555555555" }, # pipelock:ignore IBAN
                                               raw_transactions_payload: [ { "transactionId" => "t1" } ])
    raw = GocardlessAccount.connection.select_one("SELECT raw_payload::text AS p, raw_transactions_payload::text AS t FROM gocardless_accounts WHERE id = '#{account.id}'")

    assert_not_includes raw["p"], "GB33BUKB"
    assert_not_includes raw["t"], "t1"
    assert_equal "GB33BUKB20201555555555", account.reload.iban # pipelock:ignore IBAN
  end

  private

    def account_provider_stub(account_id)
      provider = mock("GoCardless")
      provider.stubs(:get_requisition).returns(status: "LN", accounts: [ account_id ])
      provider.stubs(:get_account).returns(status: "READY")
      provider.stubs(:get_account_details).returns(account: { currency: "GBP", name: "Current" })
      provider.stubs(:get_account_balances).returns(balances: [ { balanceType: "closingBooked", balanceAmount: { amount: "10.00", currency: "GBP" } } ])
      provider
    end
end
