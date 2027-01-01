# frozen_string_literal: true

require "test_helper"

class Provider::OpenBankingIoTest < ActiveSupport::TestCase
  include OpenBankingIoEnvelopes

  BASE_URL = "https://open-banking.io"

  setup do
    @provider = Provider::OpenBankingIo.new(api_key: "test-api-key", private_key: PRIVATE_KEY_BASE64)
    @provider.stubs(:sleep)
  end

  test "reads accounts with their encrypted details" do
    stub_accounts(account("a1", displayNameEnc: seal({ displayName: "Daily" })))

    assert_equal [ {
      "id" => "a1", "name" => "Daily", "iban" => "IBAN-a1", "currency" => "DKK", "type" => "CACC",
      "bank_name" => "Test Bank", "bank_country" => "DK", "needs_reconnect" => false,
      "balances" => [ { "type" => "ITBD", "amount" => "100.50", "currency" => "DKK", "captured_at" => "2026-05-04T10:00:00Z" } ]
    } ], @provider.get_accounts
    assert_requested :get, "#{BASE_URL}/api/accounts", headers: { "X-Api-Key" => "test-api-key" }
  end

  test "an account without a name of its own is named after its product, then its bank" do
    stub_accounts(account("a1", enc: seal({ product: "Savings Plus" })), account("a2", enc: seal({})))

    assert_equal [ "Savings Plus", "Test Bank" ], @provider.get_accounts.pluck("name")
  end

  test "an account without a currency has its balance's" do
    balance = { type: "ITBD", currency: "HUF", enc: seal({ amount: "1" }) }
    stub_accounts(account("a1", currency: "XXX", balances: [ balance ]), account("a2", currency: "xxx", balances: []), account("a3", balances: [ balance ]),
                  account("a4", currency: "XXX", balances: [ balance, balance.merge(type: "CLBD", currency: "EUR") ]))

    assert_equal [ "HUF", nil, "DKK", nil ], @provider.get_accounts.pluck("currency")
  end

  test "refreshes each chosen account that is still connected, and goes on past one that fails" do
    stub_accounts(account("a1"), account("a2"), account("a3"), account("a4"), account("a5", needsReconnect: true, uidEnc: nil),
                  account("a6", uidEnc: seal({ uid: "uid-a6" }, key: OpenSSL::PKey::EC.generate("prime256v1"))))
    refused = stub_refresh("a1").to_return_json(body: { failures: [ { accountId: "a1", reason: "reconnect_needed" } ] })
    down = stub_refresh("a2").to_return(status: 502)
    fine = stub_refresh("a3").to_return_json(body: { failures: [] })

    assert_equal [ { "accountId" => "a1", "reason" => "reconnect_needed" }, { "accountId" => "a2", "reason" => "server_error" },
                   { "accountId" => "a6", "reason" => "unauthorized" } ],
                 @provider.refresh(%w[a1 a2 a3 a5 a6 removed])
    [ refused, down, fine ].each { |request| assert_requested request, times: 1 }
  end

  test "asks in the order given, and leaves a slow bank's other accounts for next time" do
    stub_accounts(account("same-bank"), account("other-bank", aspspName: "Other Bank"), account("slow"))
    asked = [ stub_refresh("slow").to_timeout, stub_refresh("other-bank").to_return_json(body: { failures: [] }) ]

    assert_equal %w[slow same-bank].map { |id| { "accountId" => id, "reason" => "network_error" } },
                 @provider.refresh(%w[slow other-bank same-bank])
    asked.each { |request| assert_requested request, times: 1 }
  end

  test "a refresh stops for a rejected key or a missing payment" do
    stub_accounts(account("a1"), account("a2"))
    { 401 => Provider::OpenBankingIo::AuthenticationError, 402 => Provider::OpenBankingIo::PaymentRequiredError }.each do |status, error_class|
      stub_refresh("a1").to_return(status: status)
      assert_raises(error_class) { @provider.refresh(%w[a1 a2]) }
    end
  end

  test "a refresh that runs out of time reports the accounts it did not reach" do
    stub_accounts(account("a1"), account("a2"))
    first = stub_refresh("a1").to_return_json(body: { failures: [] })
    @provider.stubs(:monotonic_time).returns(0, 1, 121)

    assert_equal [ { "accountId" => "a2", "reason" => "out_of_time" } ], @provider.refresh(%w[a1 a2])
    assert_requested first
  end

  test "reads every page of transactions once" do
    stub_transactions(offset: 0, ids: %w[t1 t2], total: 3)
    stub_transactions(offset: 2, ids: %w[t2 t3], total: 4)

    assert_equal %w[t1 t2 t3], @provider.get_transactions("a1", from: Date.new(2026, 5, 1)).pluck("id")
  end

  test "stops when a page is empty although more were promised" do
    stub_transactions(offset: 0, ids: %w[t1], total: 9)
    stub_transactions(offset: 1, ids: [], total: 9)

    assert_equal %w[t1], @provider.get_transactions("a1", from: Date.new(2026, 5, 1)).pluck("id")
  end

  test "reads a transaction's encrypted details and leaves out the tentative ones" do
    row = { id: "t1", currency: "DKK", creditDebitIndicator: "DBIT", bookingDate: nil, valueDate: "2026-05-04", transactionDate: "2026-05-02",
            enc: seal({ amount: "12.34", creditorName: "Shop", creditorIban: "IBAN-shop", remittanceInformation: "Lunch", rawJson: "{}" }) }
    stub_request(:get, "#{BASE_URL}/api/accounts/a1/transactions").with(query: { limit: 500, offset: 0 })
      .to_return_json(body: { items: [ row ], total: 1, upcoming: [ row.merge(id: "u1") ] })

    assert_equal [ {
      "id" => "t1", "date" => "2026-05-04", "amount" => "12.34", "currency" => "DKK", "credit_debit_indicator" => "DBIT",
      "creditor_name" => "Shop", "debtor_name" => nil, "remittance_information" => "Lunch", "note" => nil
    } ], @provider.get_transactions("a1")
  end

  test "a transaction is dated when it was booked" do
    row = { id: "t1", bookingDate: "2026-05-04", valueDate: "2026-05-06", transactionDate: "2026-05-02", enc: seal({ amount: "1.00" }) }
    stub_request(:get, "#{BASE_URL}/api/accounts/a1/transactions").with(query: { limit: 500, offset: 0 }).to_return_json(body: { items: [ row ], total: 1 })

    assert_equal "2026-05-04", @provider.get_transactions("a1").sole["date"]
  end

  test "a transaction it cannot open does not hold back the others" do
    rows = [ seal({ amount: "1.00" }, version: 2), seal({ amount: "2.00" }) ].each_with_index.map { |enc, index| { id: "t#{index}", enc: enc } }
    stub_request(:get, "#{BASE_URL}/api/accounts/a1/transactions").with(query: { limit: 500, offset: 0 }).to_return_json(body: { items: rows, total: 2 })

    assert_equal [ nil, "2.00" ], @provider.get_transactions("a1").pluck("amount")
  end

  test "a read waits as long as the service asks, or half a minute when it only says too many requests" do
    stub_request(:get, "#{BASE_URL}/api/accounts")
      .to_return(status: 429, headers: { "Retry-After" => "50" }).then.to_return(status: 429).then.to_return_json(body: [])
    @provider.expects(:sleep).with(50)
    @provider.expects(:sleep).with(30)

    assert_equal [], @provider.get_accounts
  end

  test "a read gives up after three attempts, at once when the wait is long, and without waiting on a page" do
    down = stub_request(:get, "#{BASE_URL}/api/accounts").to_return(status: 502, headers: { "Retry-After" => "0" })
    @provider.expects(:sleep).with(2)
    @provider.expects(:sleep).with(4)
    assert_raises(Provider::OpenBankingIo::TemporaryError) { @provider.get_accounts }
    assert_requested down, times: 3

    [ [ { "Retry-After" => "21600" }, {} ], [ {}, { max_wait: 0 } ] ].each do |headers, options|
      WebMock.reset!
      limited = stub_request(:get, "#{BASE_URL}/api/accounts").to_return(status: 429, headers: headers)
      error = assert_raises(Provider::OpenBankingIo::TemporaryError) { @provider.get_accounts(**options) }
      assert_equal :rate_limited, error.error_type
      assert_requested limited, times: 1
    end
  end

  test "each refusal raises its own error, without the response" do
    {
      401 => Provider::OpenBankingIo::AuthenticationError,
      402 => Provider::OpenBankingIo::PaymentRequiredError,
      403 => Provider::OpenBankingIo::AuthenticationError,
      404 => Provider::OpenBankingIo::Error,
      500 => Provider::OpenBankingIo::Error
    }.each do |status, error_class|
      stub_request(:get, "#{BASE_URL}/api/accounts").to_return(status: status, body: "private details")

      error = assert_raises(Provider::OpenBankingIo::Error) { @provider.get_accounts }
      assert_instance_of error_class, error
      assert_equal "open-banking.io answered HTTP #{status}", error.message
    end
  end

  test "an unreadable response is not quoted" do
    stub_request(:get, "#{BASE_URL}/api/accounts").to_return(status: 200, body: "<html>private details")

    error = assert_raises(Provider::OpenBankingIo::Error) { @provider.get_accounts }
    assert_equal "open-banking.io returned an unreadable response", error.message
    assert_nil error.cause
  end

  test "an API key that is not one is refused without being quoted" do
    [ nil, "", "secret\nkey", "secret key" ].each do |api_key|
      error = assert_raises(Provider::OpenBankingIo::Error) { Provider::OpenBankingIo.new(api_key: api_key, private_key: PRIVATE_KEY_BASE64) }
      assert_equal "open-banking.io API key is not valid", error.message
    end
  end

  test "one account it cannot open does not hide the others, but none at all means a wrong key" do
    unreadable = account("a1", enc: seal({}, version: 2))
    stub_accounts(unreadable, account("a2"))
    assert_equal [ "a2" ], @provider.get_accounts.pluck("id")

    stub_accounts(unreadable)
    assert_raises(Provider::OpenBankingIo::DecryptionError) { @provider.get_accounts }
  end

  test "reads v3 rows, and takes the currency, the direction and the balance type from inside them" do
    skip_without_ml_kem
    stub_accounts(v3_account)
    stub_request(:get, "#{BASE_URL}/api/accounts/#{V3_ACCOUNT_ID}/transactions").with(query: { limit: 500, offset: 0 }).to_return_json(body: { total: 1, items: [
      { id: "t1", currency: "SEK", creditDebitIndicator: "CRDT", bookingDate: "2026-05-04", enc: v3_envelope("all fields of a transaction") }
    ] })
    refreshed = stub_request(:post, "#{BASE_URL}/api/sync")
      .with(body: { items: [ { accountId: V3_ACCOUNT_ID, uid: "07cc67f4-45d6-494b-adac-09b5cbc7e2b5" } ] }.to_json).to_return_json(body: { failures: [] })
    provider = v3_provider(key_user: "customer-1")

    assert_equal [ "Household", V3_IBAN, "EUR", [ { "type" => "ITBD", "amount" => "100.00", "currency" => "EUR", "captured_at" => "2026-05-04T10:00:00Z" } ] ],
                 provider.get_accounts.sole.values_at("name", "iban", "currency", "balances")
    assert_equal [ "12.50", "EUR", "DBIT", "Bäckerei Ærø 🥐" ], provider.get_transactions(V3_ACCOUNT_ID).sole.values_at("amount", "currency", "credit_debit_indicator", "creditor_name")
    assert_empty provider.refresh([ V3_ACCOUNT_ID ])
    assert_requested refreshed
  end

  test "an account of another user is not read, and its uid is not used" do
    skip_without_ml_kem
    stub_accounts(v3_account)
    provider = v3_provider(key_user: "customer-2")

    assert_raises(Provider::OpenBankingIo::DecryptionError) { provider.get_accounts }
    assert_equal [ { "accountId" => V3_ACCOUNT_ID, "reason" => "unauthorized" } ], provider.refresh([ V3_ACCOUNT_ID ])
    assert_not_requested :post, "#{BASE_URL}/api/sync"
  end

  test "a page that does not say how many rows there are is an error" do
    stub_request(:get, %r{/transactions}).to_return_json(body: { items: [] })

    assert_raises(KeyError) { @provider.get_transactions("a1") }
  end

  test "gives up on paging that never ends" do
    stub_request(:get, %r{/transactions}).to_return_json(body: { items: [ { id: "t1" } ], total: 1_000_000 })
    pages = stub_const(Provider::OpenBankingIo, :MAX_PAGES, 3) do
      assert_raises(Provider::OpenBankingIo::Error) { @provider.get_transactions("a1") }
    end
    assert_equal :invalid_response, pages.error_type
  end

  private
    def account(id, **overrides)
      { id: id, aspspName: "Test Bank", aspspCountry: "DK", currency: "DKK", accountType: "CACC", needsReconnect: false,
        enc: seal({ accountName: "Account #{id}", iban: "IBAN-#{id}" }), uidEnc: seal({ uid: "uid-#{id}" }),
        balances: [ { type: "ITBD", currency: "DKK", capturedAt: "2026-05-04T10:00:00Z", enc: seal({ amount: "100.50" }) } ] }.merge(overrides)
    end

    def v3_provider(**options)
      Provider::OpenBankingIo.new(api_key: "test-api-key", private_key_v3: v3_key, **options)
    end

    def stub_accounts(*accounts)
      stub_request(:get, "#{BASE_URL}/api/accounts").to_return_json(body: accounts)
    end

    def stub_refresh(id)
      stub_request(:post, "#{BASE_URL}/api/sync").with(body: { items: [ { accountId: id, uid: "uid-#{id}" } ] }.to_json)
    end

    def stub_transactions(offset:, ids:, total:)
      rows = ids.map { |id| { id: id, currency: "DKK", creditDebitIndicator: "DBIT", bookingDate: "2026-05-04", enc: seal({ amount: "1.00" }) } }
      stub_request(:get, "#{BASE_URL}/api/accounts/a1/transactions").with(query: { from: "2026-05-01", limit: 500, offset: offset })
        .to_return_json(body: { items: rows, total: total, upcoming: [] })
    end
end
