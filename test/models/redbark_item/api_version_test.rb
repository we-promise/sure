require "test_helper"

# A Redbark connection moving between API v1 and v2. Accounts are stored under
# their v1 UUIDs, and the v2 client decodes to the same ones.
class RedbarkItem::ApiVersionTest < ActiveSupport::TestCase
  BASE = "https://api.redbark.com/v2"
  CONN = "conn_1VgEh72lXvTXkH"
  CONN_UUID = "00000000-0000-4000-8000-000000000001"
  LINKED = [ "123e4567-e89b-42d3-a456-426614174000", "acct_YQJpYwUy3rd7jMxOt7hQG" ].freeze

  setup do
    @item = redbark_items(:one)
    @item.redbark_accounts.destroy_all
    @linked = store_account(LINKED.first, "Everyday")
    @linked.ensure_account_provider!(accounts(:depository))
    @skipped = store_account("22222222-2222-4222-8222-222222222222", "Old saver", ignored: true)
    @entry = @linked.current_account.entries.create!(
      name: "Groceries", date: 3.days.ago.to_date, amount: 42.5, currency: "USD", entryable: Transaction.new,
      source: "redbark", external_id: "redbark_raw-1"
    )
    stub_request(:get, "#{BASE}/me").to_return(json(key: { legacy: true, scopes: [] }))
    stub_request(:get, "#{BASE}/connections?limit=100").to_return(json(data: [ { id: CONN, provider: "fiskil", category: "banking", status: "active" } ]))
    stub_request(:get, %r{#{BASE}/transactions}).to_return(json(data: [ transaction("txn_fk_raw-1", -4250, "debit"), transaction("txn_fk_raw-2", 10_000, "credit") ]))
    stub_request(:get, %r{#{BASE}/balances}).to_return(json(data: [ { account: LINKED.last, current: { amount: 123_456, currency: "aud" }, available: nil, currency: "aud" } ]))
    stub_upstream(LINKED, [ @skipped.redbark_account_id, encode(@skipped.redbark_account_id) ])
  end

  test "a first v2 sync keeps every account, link and entry" do
    assert_no_difference("RedbarkAccount.count") do
      assert_difference("Transaction.count", 1) { sync("v2") }
    end

    assert_equal [ LINKED.first, CONN_UUID ], @linked.reload.values_at(:redbark_account_id, :connection_id)
    assert_equal BigDecimal("1234.56"), @linked.current_balance
    assert @skipped.reload.ignored
    assert_equal BigDecimal("42.5"), @entry.reload.amount, "the purchase keeps its sign"
    assert_equal BigDecimal("-100"), @linked.current_account.entries.find_by!(external_id: "redbark_raw-2").amount
    assert_equal "v2", @item.reload.raw_payload["api_version"]
  end

  test "going back to v1 and forward again adds nothing" do
    sync("v2")
    stub_v1

    assert_no_difference([ "RedbarkAccount.count", "Transaction.count" ]) do
      sync("v1")
      sync("v2")
    end
    assert_equal "v2", @item.reload.raw_payload["api_version"]
  end

  # The encoding of v2 ids isn't documented. If it changes, every stored account
  # looks removed, and pruning would destroy the skipped one.
  test "a version change that recognises no stored account stops before touching anything" do
    stub_upstream([ nil, "acct_1VgEh72lXvTXkH" ])

    assert_no_difference([ "RedbarkAccount.count", "Transaction.count" ]) do
      error = assert_raises(Provider::Redbark::Error) { sync("v2") }
      assert_equal :accounts_changed, error.error_type
    end

    assert_not_requested :get, %r{#{BASE}/(transactions|balances)}
    assert_nil @item.reload.raw_payload.to_h["api_version"], "the next sync checks again"
  end

  test "a stopped sync tells the user what to do" do
    stub_upstream([ nil, "acct_1VgEh72lXvTXkH" ])
    Rails.configuration.x.redbark.stubs(:api_version).returns("v2")
    sync = @item.syncs.create!

    assert_raises(Provider::Redbark::Error, ProviderItem::Syncer::SafeSyncError) { RedbarkItem::Syncer.new(@item).perform_sync(sync) }

    assert_includes sync.reload.sync_stats["errors"].pluck("message"), I18n.t("redbark_items.errors.accounts_not_recognised")
  end

  test "an empty account list does not use the check up" do
    stub_upstream
    sync("v2")
    stub_upstream([ nil, "acct_1VgEh72lXvTXkH" ])

    assert_no_difference("RedbarkAccount.count") do
      assert_raises(Provider::Redbark::Error) { sync("v2") }
    end
  end

  # v2 keeps listing an account the bank closed, and answers 404 for its data.
  test "a closed account is kept and not asked for data" do
    stub_upstream(LINKED, status: "unavailable")

    result = sync("v2")

    assert result.all? { |account| account[:success] }
    assert RedbarkAccount.exists?(@linked.id)
    assert_nil @item.reload.raw_payload["errors"]
    assert_not_requested :get, %r{#{BASE}/(transactions|balances)}
  end

  test "a closed account's stored balance does not replace a correction" do
    sync("v2")
    account = @linked.reload.current_account
    account.set_current_balance(0)
    stub_upstream(LINKED, status: "unavailable")

    2.times { sync("v2") }

    assert_equal 0, account.reload.balance
  end

  test "transactions stored before an account closed are still added" do
    @linked.update!(raw_transactions_payload: [ { id: "raw-9", status: "posted", date: 4.days.ago.to_date.iso8601, description: "Last one", amount: "-5.00", direction: "debit" } ])
    stub_upstream(LINKED, status: "unavailable")

    sync("v2")

    assert @linked.current_account.entries.exists?(external_id: "redbark_raw-9")
  end

  test "a closed account listed without a name counts as closed" do
    @linked.update!(current_balance: 500)
    stub_request(:get, "#{BASE}/accounts?limit=100").to_return(json(data: [ { id: LINKED.last, connection: CONN, name: nil, status: "unavailable" } ]))

    assert_no_changes(-> { @linked.current_account.reload.balance }) { sync("v2") }
    assert_not_requested :get, %r{#{BASE}/transactions}
  end

  test "a rate limit on one account's transactions doesn't stop the others being asked" do
    link_two { Depository.new }
    limited = stub_request(:get, %r{#{BASE}/transactions}).to_return(rate_limited)

    sync("v2")

    assert_requested limited, times: 2
    assert_equal 2, @item.reload.raw_payload["errors"].size
  end

  test "a closed account Sure doesn't have yet is not added or offered" do
    uuid = "0b7f3f0e-7c1d-4a55-9d2b-6c1f0a9e4d21"
    closed = [ nil, Provider::Redbark::V2Normalizer.encode_id(uuid, "acct") ]
    stub_upstream(LINKED, closed)
    sync("v2")
    @item.redbark_accounts.find_by!(redbark_account_id: uuid).destroy!

    stub_upstream(LINKED, closed, status: "unavailable")
    sync("v2")

    assert_not @item.redbark_accounts.exists?(redbark_account_id: uuid)
    assert_empty RedbarkItem::AccountFlow.new(family: @item.family, item: @item).send(:fetch_accounts)
  end

  test "a stored account that closes before it is linked is dropped, unless the user skipped it" do
    waiting = store_account("0b7f3f0e-7c1d-4a55-9d2b-6c1f0a9e4d21", "Waiting")
    stub_upstream(*[ waiting, @skipped ].map { |row| [ nil, encode(row.redbark_account_id) ] }, status: "unavailable")

    sync("v2")

    assert_not RedbarkAccount.exists?(waiting.id)
    assert RedbarkAccount.exists?(@skipped.id)
  end

  test "a stored account that closes is dropped when no open account is left" do
    @linked.account_provider.destroy!
    @skipped.destroy!
    stub_upstream(LINKED, status: "unavailable")

    sync("v2")

    assert_not RedbarkAccount.exists?(@linked.id)
  end

  test "an empty account list drops nothing" do
    @linked.account_provider.destroy!
    stub_upstream

    assert_no_difference("RedbarkAccount.count") { sync("v2") }
  end

  test "setup doesn't offer a stored account that has closed" do
    waiting = store_account("0b7f3f0e-7c1d-4a55-9d2b-6c1f0a9e4d21", "Waiting")
    stub_upstream(LINKED, [ nil, encode(waiting.redbark_account_id) ])
    assert_equal [ waiting ], accounts_offered

    stub_upstream([ nil, encode(waiting.redbark_account_id) ], status: "unavailable")
    assert_empty accounts_offered
  end

  test "a balance the bank didn't give keeps the last one and is logged" do
    @linked.update!(current_balance: 77)
    stub_request(:get, %r{#{BASE}/balances}).to_return(json(data: [ { account: LINKED.last, current: nil, available: nil, currency: "aud", freshness: "unavailable" } ]))

    assert_difference -> { DebugLogEntry.where("message LIKE ?", "%no balance%").count }, 1 do
      sync("v2")
    end
    assert_equal 77, @linked.reload.current_balance
  end

  test "one loan's bank failing leaves the other loan its details" do
    loans = link_two { Loan.new(rate_type: "variable") }
    loans.last.update!(account_details_fetched_at: 1.day.ago)
    stub_request(:get, "#{BASE}/accounts/#{LINKED.last}/details").to_return(json(account: LINKED.last, lending_rate: "0.0675"))
    Provider::Redbark::V2.any_instance.stubs(:sleep)

    [ 424, 503, :timeout, OpenSSL::SSL::SSLError ].each do |status|
      # The loan that fails is asked last, so what the other gave must survive it.
      loans.first.update!(raw_account_details_payload: nil, account_details_fetched_at: nil)
      details = stub_request(:get, "#{BASE}/accounts/acct_1VgEh72lXvTXkH/details")
      if status == :timeout
        details.to_timeout
      elsif status.is_a?(Class)
        details.to_raise(status)
      else
        details.to_return(status: status, body: { error: { code: "upstream_unavailable", message: "Bank refused" } }.to_json)
      end

      sync("v2")

      assert_equal "0.0675", loans.first.reload.raw_account_details_payload&.dig("lendingRate"), "for #{status}"
      assert_nil loans.last.reload.raw_account_details_payload
    end
  end

  test "a rate limit keeps the details read, and nothing is asked for twice" do
    link_two { Loan.new(rate_type: "variable") }
    read = ->(request) { json(account: request.uri.path[/acct_\w+/], lending_rate: "0.0675") }
    details = stub_request(:get, %r{#{BASE}/accounts/acct_\w+/details}).to_return(read, rate_limited)

    sync("v2")

    assert_requested details, times: 2
    assert_equal [ "0.0675", nil ], @item.redbark_accounts.map { |row| row.raw_account_details_payload&.dig("lendingRate") }.sort_by(&:to_s).reverse
  end

  test "the loan a rate limit left out is asked first next time" do
    loans = link_two { Loan.new(rate_type: "variable") }
    read = ->(request) { json(account: request.uri.path[/acct_\w+/], lending_rate: "0.0675") }
    stub_request(:get, %r{#{BASE}/accounts/acct_\w+/details}).to_return(read, rate_limited).then.to_return(read, rate_limited)

    2.times { sync("v2") }

    assert_equal %w[0.0675 0.0675], loans.map { |loan| loan.reload.raw_account_details_payload&.dig("lendingRate") }
  end

  test "a card refused for a rate limit is due again on the next sync" do
    cards = link_two { CreditCard.new }
    details = stub_request(:get, %r{#{BASE}/accounts/acct_\w+/details}).to_return(rate_limited)

    sync("v2")

    assert_requested details, times: 2
    assert_equal [ nil, nil ], cards.map { |card| card.reload.account_details_fetched_at }
  end

  test "setup stops the same way" do
    stub_upstream([ nil, "acct_1VgEh72lXvTXkH" ])

    Rails.configuration.x.redbark.stubs(:api_version).returns("v2")

    flow = RedbarkItem::AccountFlow.new(family: @item.family, item: @item)

    assert_no_difference("RedbarkAccount.count") do
      result = flow.select_accounts_result(accountable_type: "Depository")
      assert result.provider_error?
      assert_equal I18n.t("redbark_items.errors.accounts_not_recognised"), result.message
    end

    store_account("0b7f3f0e-7c1d-4a55-9d2b-6c1f0a9e4d21", "Waiting")
    assert_empty accounts_offered
  end

  test "setup still offers stored accounts when Redbark can't be reached" do
    waiting = store_account("0b7f3f0e-7c1d-4a55-9d2b-6c1f0a9e4d21", "Waiting")
    stub_request(:get, "#{BASE}/accounts?limit=100").to_return(status: 404, body: "{}")

    assert_equal [ waiting ], accounts_offered
  end

  test "one recognised account is enough, and the missing one is pruned as before" do
    stub_upstream(LINKED)

    sync("v2")

    assert_not RedbarkAccount.exists?(@skipped.id)
    assert RedbarkAccount.exists?(@linked.id)
  end

  # Someone who reconnects their only bank gets all new accounts. Only a version
  # change makes that suspicious.
  test "all new accounts are taken as they come once the version is recorded" do
    sync("v2")
    stub_upstream([ nil, "acct_1VgEh72lXvTXkH" ])

    sync("v2")

    assert_not RedbarkAccount.exists?(@skipped.id)
    assert RedbarkAccount.exists?(redbark_account_id: CONN_UUID)
  end

  test "an item synced before versions were recorded counts as v1" do
    stub_v1(ids: [ "33333333-3333-4333-8333-333333333333" ])

    sync("v1")

    assert RedbarkAccount.exists?(redbark_account_id: "33333333-3333-4333-8333-333333333333")
  end

  test "a key without the read scopes stops the sync before any data call" do
    stub_request(:get, "#{BASE}/me").to_return(json(key: { legacy: false, scopes: %w[connections:read] }))

    error = assert_raises(Provider::Redbark::AuthenticationError) { sync("v2") }

    assert_match "data:read", error.message
    assert_not_requested :get, %r{#{BASE}/accounts}
    assert @item.reload.requires_update?
  end

  private
    def sync(version)
      Rails.configuration.x.redbark.stubs(:api_version).returns(version)
      @item.reload.import_latest_redbark_data
      @item.process_accounts
    end

    def store_account(id, name, **attrs)
      @item.redbark_accounts.create!(redbark_account_id: id, connection_id: CONN_UUID, name: name, currency: "AUD", provider: "fiskil", **attrs)
    end

    # What the setup page lists: it fetches first, then reads the stored rows.
    def accounts_offered
      Rails.configuration.x.redbark.stubs(:api_version).returns("v2")
      flow = RedbarkItem::AccountFlow.new(family: @item.family, item: @item.reload)
      flow.import_accounts_with_user_facing_error
      flow.unlinked_provider_accounts.to_a
    end

    def link_two
      rows = [ @linked, store_account(CONN_UUID, "Second") ].each do |row|
        row.account_provider&.destroy!
        row.reload.ensure_account_provider!(@item.family.accounts.create!(name: row.name, balance: 100, currency: "AUD", accountable: yield))
      end
      stub_upstream(LINKED, [ CONN_UUID, "acct_1VgEh72lXvTXkH" ])
      rows
    end

    def rate_limited
      { status: 429, body: { error: { code: "rate_limited", message: "Slow down" } }.to_json, headers: { "Retry-After" => "120" } }
    end

    def encode(uuid) = Provider::Redbark::V2Normalizer.encode_id(uuid, "acct")

    def stub_upstream(*pairs, status: "available")
      stub_request(:get, "#{BASE}/accounts?limit=100").to_return(json(data: pairs.map { |_uuid, id|
        { id: id, connection: CONN, provider: "fiskil", name: "Account #{id}", type: "savings", currency: "aud", status: status }
      }))
    end

    def stub_v1(ids: [ @linked, @skipped ].map(&:redbark_account_id))
      v1 = "https://api.redbark.com/v1"
      stub_request(:get, %r{#{v1}/accounts}).to_return(json(data: ids.map { |id| { id: id, connectionId: CONN_UUID, provider: "fiskil", name: "Account", currency: "AUD" } }))
      stub_request(:get, "#{v1}/connections").to_return(json(data: [ { id: CONN_UUID, category: "banking", status: "active" } ]))
      stub_request(:get, %r{#{v1}/transactions}).to_return(json(data: [
        { id: "raw-1", status: "posted", date: 3.days.ago.to_date.iso8601, description: "Groceries", amount: "-42.50", direction: "debit" },
        { id: "raw-2", status: "posted", date: 3.days.ago.to_date.iso8601, description: "Pay", amount: "100.00", direction: "credit" }
      ]))
      stub_request(:get, %r{#{v1}/balances}).to_return(json(data: []))
    end

    def transaction(id, amount, direction)
      { id: id, account: LINKED.last, status: "posted", date: 3.days.ago.to_date.iso8601, description: "Row #{id}",
        amount: { amount: amount, currency: "aud" }, direction: direction }
    end

    def json(body)
      { status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" } }
    end
end
