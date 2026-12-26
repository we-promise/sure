# frozen_string_literal: true

require "test_helper"

class OpenfeedItem::SyncTest < ActiveSupport::TestCase
  API_URL = "https://api.openfeed.au"
  ISSUER = "https://auth.openfeed.au"
  ACCOUNT_URL = "#{API_URL}/v1/banking/accounts/acc_everyday"

  test "a sync renews the sign-in, then brings in the balance and transactions" do
    freeze_time
    item = openfeed_items(:one)
    item.update!(**OpenfeedTestHelper.keys, access_token: "old-access", access_token_expires_at: 1.hour.ago)
    item.family.update!(timezone: "Australia/Sydney")
    account = item.family.accounts.create!(name: "Everyday", balance: 0, currency: "AUD", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: openfeed_accounts(:everyday))

    stub_request(:get, "#{ISSUER}/.well-known/openid-configuration")
      .to_return(status: 200, body: { issuer: ISSUER, token_endpoint: "#{ISSUER}/token" }.to_json)
    # openfeed's API refuses a token that was refreshed without naming the API
    stub_request(:post, "#{ISSUER}/token")
      .with(body: hash_including(grant_type: "refresh_token", refresh_token: "test-refresh", resource: API_URL))
      .to_return(status: 200, body: { access_token: "new-access", expires_in: 300 }.to_json)
    stub_data("#{API_URL}/v1/banking/accounts", [
      { accountId: "acc_everyday", displayName: "Everyday", providerName: "ANZ", productCategory: "TRANS_AND_SAVINGS_ACCOUNTS" }
    ])
    stub_data("#{ACCOUNT_URL}/balance", { accountId: "acc_everyday", currency: "AUD", currentBalance: "1234.56" })
    stub_data("#{ACCOUNT_URL}/transactions?oldestDate=#{item.default_sync_start_date}", [
      { transactionId: "t1", accountId: "acc_everyday", status: "POSTED", amount: "-12.50",
        postedDateTime: "2026-03-09T20:00:00Z", description: "Coffee" },
      { transactionId: "t2", accountId: "acc_everyday", status: "PENDING", amount: "-30.00",
        executionDateTime: Time.current.iso8601, description: "Lunch" }
    ])

    item.perform_sync(Sync.create!(syncable: item))

    pending, entry = account.entries.where(source: "openfeed").order(date: :desc)
    assert pending.transaction.pending?
    assert_equal [ 30, "Lunch" ], [ pending.amount, pending.name ]
    assert_not entry.transaction.pending?
    assert_equal [ BigDecimal("12.50"), Date.new(2026, 3, 10), "Coffee" ], [ entry.amount, entry.date, entry.name ]
    assert_equal BigDecimal("1234.56"), account.reload.balance
  end

  private
    def stub_data(url, data)
      stub_request(:get, url)
        .with(headers: { "Authorization" => "DPoP new-access" })
        .to_return(status: 200, body: { data: data }.to_json)
    end
end
