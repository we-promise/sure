require "test_helper"

# Payloads follow the Redbark v2 OpenAPI spec, https://api.redbark.com/v2/openapi.json,
# info.version 2026-10-01.wattle, fetched 2026-12-07 (sha256 4695a108a099cd9c...) and again
# 2026-12-21 (sha256 295903331249aea3..., republished under the same version; every field
# read here is unchanged).
# Transaction id tags (fk, ak, pl, do, st) are from the v2 overview page. Every id,
# name and amount here is synthetic.
class Provider::Redbark::V2NormalizerTest < ActiveSupport::TestCase
  N = Provider::Redbark::V2Normalizer

  # Worked out independently of the codec under test: the UUID as a 128-bit integer,
  # written in base62 over 0-9A-Za-z.
  UUID_A = "123e4567-e89b-42d3-a456-426614174000"
  BASE62_A = "YQJpYwUy3rd7jMxOt7hQG"
  UUID_B = "00000000-0000-4000-8000-000000000001"
  BASE62_B = "1VgEh72lXvTXkH"

  test "money divides by the currency's minor unit conversion and formats to its precision" do
    {
      [ -4250, "aud" ] => "-42.50",
      [ 0, "AUD" ] => "0.00",
      [ 5, "aud" ] => "0.05",
      [ 123_456_789_012_345, "aud" ] => "1234567890123.45",
      [ 500, "jpy" ] => "500",
      [ -500, "jpy" ] => "-500",
      [ -4250, "kwd" ] => "-4.250"
    }.each do |(amount, currency), expected|
      assert_equal expected, N.money({ amount: amount, currency: currency }), "#{amount} #{currency}"
    end
  end

  test "money gives the same string as v1 for the same AUD value" do
    v1_amount = "-4.50"
    assert_equal v1_amount, N.money({ amount: -450, currency: "aud" })
  end

  test "money is nil for a currency whose conversion is not a power of ten, or that is unknown" do
    Rails.logger.expects(:warn).with(regexp_matches(/MGA/)).once
    Rails.logger.expects(:warn).with(regexp_matches(/ZZQ/)).once

    assert_nil N.money({ amount: 25, currency: "mga" })
    assert_nil N.money({ amount: 25, currency: "zzq" })
  end

  test "money is nil when the payload is missing or malformed" do
    Rails.logger.stubs(:warn)

    assert_nil N.money(nil)
    assert_nil N.money({ amount: nil, currency: "aud" })
    assert_nil N.money({ amount: "4250", currency: "aud" })
    assert_nil N.money({ amount: 42.5, currency: "aud" })
    assert_nil N.money({ amount: 4250, currency: nil })
  end

  test "transaction ids lose their provider tag" do
    %w[fk ak pl do st].each do |tag|
      assert_equal "bank_tx_d69e", N.transaction_id("txn_#{tag}_bank_tx_d69e"), tag
    end
  end

  test "transaction ids without a two-letter tag pass through" do
    assert_equal "bank_tx_d69e", N.transaction_id("bank_tx_d69e")
    assert_equal "txn_abc_1", N.transaction_id("txn_abc_1")
    assert_nil N.transaction_id(nil)
  end

  test "account and connection ids decode to the UUID they encode" do
    assert_equal UUID_A, N.decode_id("acct_#{BASE62_A}", "acct")
    assert_equal UUID_B, N.decode_id("conn_#{BASE62_B}", "conn")
  end

  test "a UUID encodes to its account or connection id" do
    assert_equal "acct_#{BASE62_A}", N.encode_id(UUID_A, "acct")
    assert_equal "conn_#{BASE62_B}", N.encode_id(UUID_B.upcase, "conn")
    assert_raises(ArgumentError) { N.encode_id("not-a-uuid", "acct") }
  end

  test "an id that fails the pattern, overflows 128 bits or is not canonical is rejected" do
    [
      "acct_7n42DGM5Tflk9n8mt7Fhc8",   # 2**128, one past the largest UUID
      "acct_0#{BASE62_A}",             # decodes to UUID_A but re-encodes without the zero
      "conn_#{BASE62_A}",              # wrong prefix for an account
      "acct_YQJp-YwUy",                # outside the alphabet
      "acct_#{BASE62_A}xy",            # 23 characters
      "acct_",
      nil
    ].each do |id|
      assert_nil N.decode_id(id, "acct"), id.inspect
    end
  end

  test "account maps every v2 field onto the v1 shape" do
    result = N.account({
      id: "acct_#{BASE62_A}", object: "account_item", connection: "conn_#{BASE62_B}",
      provider: "fiskil", category: "banking", name: "Everyday", nickname: nil, type: "transaction",
      institution: { id: "inst_fk_test", name: "Test Bank", logo: "https://example.test/logo.png" },
      account_number: "1234", currency: "aud", status: "available"
    })

    assert_equal({
      id: UUID_A, connectionId: UUID_B, provider: "fiskil", name: "Everyday", type: "transaction",
      institutionName: "Test Bank", accountNumber: "1234", currency: "AUD", accountStatus: "available"
    }, result)
  end

  test "account is nil when its id or connection does not decode" do
    Rails.logger.stubs(:warn)

    assert_nil N.account({ id: "acct_0#{BASE62_A}", connection: "conn_#{BASE62_B}", currency: "aud" })
    assert_nil N.account({ id: "acct_#{BASE62_A}", connection: "conn_bad-id", currency: "aud" })
  end

  test "connection maps every v2 field onto the v1 shape" do
    result = N.connection({
      id: "conn_#{BASE62_B}", object: "connection", provider: "fiskil", category: "banking",
      institution: { id: "inst_fk_test", name: "Test Bank", logo: nil }, status: "active",
      last_refreshed_at: "2026-08-21T09:30:00.000Z", created: "2026-08-01T09:30:00.000Z"
    })

    assert_equal({
      id: UUID_B, provider: "fiskil", category: "banking", institutionId: "inst_fk_test",
      institutionName: "Test Bank", institutionLogo: nil, status: "active",
      lastRefreshedAt: "2026-08-21T09:30:00.000Z", createdAt: "2026-08-01T09:30:00.000Z"
    }, result)
  end

  test "balance converts both amounts and decodes the account" do
    result = N.balance({
      object: "balance", account: "acct_#{BASE62_A}",
      current: { amount: -125_000, currency: "aud" }, available: { amount: 500_00, currency: "aud" },
      currency: "aud", freshness: "fresh"
    })

    assert_equal({ accountId: UUID_A, currentBalance: "-1250.00", availableBalance: "500.00", currency: "AUD" }, result)
  end

  test "transaction maps every v2 field, keeps the provider category under category and converts in the row's own currency" do
    result = N.transaction({
      id: "txn_fk_bank_tx_0001", object: "transaction", account: "acct_#{BASE62_A}", status: "posted",
      date: "2026-08-20", datetime: "2026-08-20T10:00:00+10:00", post_date: "2026-08-21",
      post_datetime: nil, value_date: nil, value_datetime: nil, description: "COFFEE",
      reference: "REF1", extended_description: "Coffee shop", payer: nil, payee: nil,
      amount: { amount: -500, currency: "jpy" }, direction: "debit", provider_category: "groceries",
      category: "cat_1", merchant_name: "Coffee", merchant_category_code: "5814"
    })

    assert_equal({
      id: "bank_tx_0001", accountId: UUID_A, status: "posted", date: "2026-08-20",
      datetime: "2026-08-20T10:00:00+10:00", postDate: "2026-08-21", postDatetime: nil,
      valueDate: nil, valueDatetime: nil, description: "COFFEE", amount: "-500", direction: "debit",
      merchantName: "Coffee", merchantCategoryCode: "5814", reference: "REF1",
      extendedDescription: "Coffee shop", category: "groceries", transactionCurrency: "JPY"
    }, result)
  end
end
