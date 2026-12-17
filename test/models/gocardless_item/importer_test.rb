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

    merged = @importer.send(:merge_transactions, [ held, booked, old_hold ].map(&:with_indifferent_access), [],
                            covered_from: 30.days.ago.to_date)

    assert_equal %w[booked old-hold], merged.map { |t| t["transactionId"] }.sort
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
end
