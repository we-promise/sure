require "test_helper"

class OpenfeedItemTest < ActiveSupport::TestCase
  include SqlQueryCapture

  DISCOVERY_URL = "https://auth.openfeed.au/.well-known/openid-configuration"
  TOKEN_URL = "https://auth.openfeed.au/token"
  REVOCATION_URL = "https://auth.openfeed.au/revoke"
  ACCOUNTS_URL = "https://api.openfeed.au/v1/banking/accounts"

  setup do
    @item = openfeed_items(:one)
    @item.update!(OpenfeedTestHelper.keys)

    stub_request(:get, DISCOVERY_URL).to_return(
      status: 200,
      body: { issuer: "https://auth.openfeed.au", token_endpoint: TOKEN_URL, revocation_endpoint: REVOCATION_URL }.to_json
    )
  end

  test "a new connection gets its own two keys" do
    item = families(:empty).openfeed_items.create!(name: "openfeed")

    app_key, dpop_key = [ item.app_private_key, item.dpop_private_key ].map { |pem| OpenSSL::PKey::RSA.new(pem) }
    assert app_key.private?
    assert dpop_key.private?
    assert_not_equal app_key.to_pem, dpop_key.to_pem
  end

  test "the public key set can be pasted into openfeed" do
    key = JSON.parse(@item.public_jwks)["keys"].sole

    assert_empty %w[kty n e kid] - key.keys
    assert_not key.key?("d")
  end

  test "is registered once it has the app's two ids" do
    assert @item.registered?

    assert_not OpenfeedItem.new(app_id: "", client_id: "app-a1").registered?
    assert_not OpenfeedItem.new(app_id: "a1", client_id: "").registered?
  end

  test "is connected once it has a refresh token and a grant" do
    assert @item.connected?
    assert @item.credentials_configured?

    assert_not OpenfeedItem.new(refresh_token: "", grant_id: "g1").connected?
    assert_not OpenfeedItem.new(refresh_token: "test-refresh", grant_id: "").connected?
  end

  test "only a connection that is signed in takes part in the family sync" do
    keys_only = @item.family.openfeed_items.create!(name: "openfeed")
    without_grant = @item.family.openfeed_items.create!(name: "openfeed", refresh_token: "test-refresh")

    syncable = @item.family.openfeed_items.syncable

    assert_includes syncable, @item
    assert_not_includes syncable, keys_only
    assert_not_includes syncable, without_grant
  end

  test "a connection being deleted neither syncs nor offers accounts" do
    @item.update!(scheduled_for_deletion: true)

    assert_not_includes @item.family.openfeed_items.syncable, @item
    assert_not @item.family.can_connect_openfeed?
  end

  test "deleting a connection revokes its refresh token" do
    revocation = stub_request(:post, REVOCATION_URL).with(body: hash_including(token: "test-refresh")).to_return(status: 200)

    assert_no_difference(-> { DebugLogEntry.count }) { @item.destroy! }

    assert_requested revocation, times: 1
  end

  test "a refused revocation is logged and does not stop the deletion" do
    stub_request(:post, REVOCATION_URL).to_return(status: 400, body: { error: "invalid_client" }.to_json)

    assert_difference(-> { DebugLogEntry.where(family: @item.family, provider_key: "openfeed").count }, 1) { @item.destroy! }

    assert_not OpenfeedItem.exists?(@item.id)
  end

  test "an unreachable openfeed neither stops nor delays a deletion" do
    discovery = stub_request(:get, DISCOVERY_URL).to_timeout
    Provider::Openfeed::Connection.expects(:sleep).never

    assert_difference(-> { DebugLogEntry.where(provider_key: "openfeed").count }, 1) { @item.destroy! }

    assert_not OpenfeedItem.exists?(@item.id)
    assert_requested discovery, times: 1
  end

  test "a family can be deleted while openfeed is unreachable" do
    family = Family.create!(name: "Leaving", currency: "AUD")
    family.openfeed_items.create!(name: "openfeed", app_id: "a1", client_id: "app-a1", refresh_token: "test-refresh")
    discovery = stub_request(:get, DISCOVERY_URL).to_timeout

    family.destroy!

    assert_not Family.exists?(family.id)
    assert_requested discovery, times: 1
  end

  test "a deletion that is rolled back leaves the connection signed in" do
    OpenfeedItem.transaction do
      @item.destroy!
      raise ActiveRecord::Rollback
    end

    assert OpenfeedItem.find(@item.id).connected?
    assert_not_requested :any, /openfeed/
  end

  test "deleting a connection revokes the token stored since it was loaded" do
    OpenfeedItem.find(@item.id).update!(refresh_token: "newer-refresh")
    revocation = stub_request(:post, REVOCATION_URL).with(body: hash_including(token: "newer-refresh")).to_return(status: 200)

    @item.destroy!

    assert_requested revocation, times: 1
  end

  test "deleting a connection that never signed in requests nothing" do
    @item.update!(refresh_token: nil)

    @item.destroy!

    assert_not_requested :any, /openfeed/
  end

  test "sums up what is linked and what awaits setup" do
    everyday, home_loan = openfeed_accounts(:everyday), openfeed_accounts(:home_loan)
    assert_equal "0 synced, 2 need setup", OpenfeedItem.find(@item.id).sync_status_summary

    account = @item.family.accounts.create!(name: "Linked", balance: 0, currency: "AUD", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: everyday)
    home_loan.update!(ignored: true)
    assert_equal "1 account synced", OpenfeedItem.find(@item.id).sync_status_summary

    assert_equal "No accounts found", families(:empty).openfeed_items.create!(name: "openfeed").sync_status_summary
  end

  test "names each bank it reaches once" do
    assert_equal "No institutions connected", @item.institution_summary

    @item.openfeed_accounts.each { |openfeed_account| openfeed_account.update!(institution_metadata: { name: "ANZ" }) }

    assert_equal [ { "name" => "ANZ" } ], @item.connected_institutions
    assert_equal "1 institution", @item.institution_summary
  end

  test "asks for sign-in when the last one ended or never reached a grant" do
    assert_not @item.credentials_update_required?

    @item.status = :requires_update
    assert @item.credentials_update_required?

    @item.assign_attributes(status: :good, grant_id: nil)
    assert @item.credentials_update_required?

    @item.refresh_token = nil
    assert_not @item.credentials_update_required?
  end

  test "dates by Sydney's calendar when the family's zone is unusable" do
    [ nil, "", "Mars/Olympus" ].each do |zone|
      @item.family.update_columns(timezone: zone)

      assert_equal "Australia/Sydney", @item.time_zone.name, zone.inspect
    end
  end

  test "finds the date by the family's calendar, or Sydney's without a usable zone" do
    time = Time.utc(2026, 3, 10, 20)

    { "America/New_York" => Date.new(2026, 3, 10), nil => Date.new(2026, 3, 11) }.each do |zone, date|
      @item.family.update_columns(timezone: zone)

      assert_equal date, @item.local_date(time), zone.inspect
      travel_to(time) { assert_equal date, @item.local_date, zone.inspect }
    end
  end

  test "builds its clients only once they can be used" do
    assert_instance_of Provider::Openfeed::Auth, @item.openfeed_auth
    assert_instance_of Provider::Openfeed, @item.openfeed_provider

    @item.grant_id = nil
    assert_nil @item.openfeed_provider

    @item.client_id = nil
    assert_nil @item.openfeed_auth
  end

  test "stores a sign-in's tokens and marks the connection good" do
    @item.update!(status: :requires_update)

    freeze_time do
      @item.store_tokens!(tokens(access_token: "test-access", refresh_token: "r2", grant_id: "g2", expires_in: 300))

      @item.reload
      assert_equal %w[test-access r2 g2], [ @item.access_token, @item.refresh_token, @item.grant_id ]
      assert_equal 300.seconds.from_now, @item.access_token_expires_at
      assert @item.good?
    end
  end

  test "keeps the grant when a refresh names none" do
    @item.store_tokens!(tokens(grant_id: nil))

    assert_equal "g1", @item.reload.grant_id
  end

  test "reuses an access token that is still good" do
    @item.update!(access_token: "test-access", access_token_expires_at: 5.minutes.from_now)

    assert_equal "test-access", @item.fresh_access_token
    assert_not_requested :any, /auth\.openfeed\.au/
  end

  test "refreshes an access token about to expire" do
    @item.update!(access_token: "test-access", access_token_expires_at: 30.seconds.from_now)
    stub_refresh

    queries = capture_sql_queries { assert_equal "new-access", @item.fresh_access_token }

    assert queries.grep(/openfeed_items.*FOR UPDATE/m).any?
    assert_requested :post, TOKEN_URL, times: 1
  end

  test "refreshes a token the API just refused" do
    @item.update!(access_token: "test-access", access_token_expires_at: 5.minutes.from_now)
    stub_refresh

    assert_equal "new-access", @item.fresh_access_token(rejected: @item.access_token)
  end

  test "saves a rotated refresh token" do
    stub_refresh(refresh_token: "r2")

    @item.fresh_access_token

    assert_equal "r2", @item.reload.refresh_token
  end

  test "uses tokens another process refreshed meanwhile" do
    first = OpenfeedItem.find(@item.id)
    second = OpenfeedItem.find(@item.id)
    stub_refresh(refresh_token: "r2")
    first.fresh_access_token

    assert_equal "new-access", second.fresh_access_token
    assert_requested :post, TOKEN_URL, times: 1
  end

  test "uses tokens another process refreshed even while openfeed's sign-in is down" do
    OpenfeedItem.find(@item.id).store_tokens!(tokens(access_token: "their-access"))
    stub_request(:get, "https://auth.openfeed.au/.well-known/openid-configuration").to_return(status: 503)
    Provider::Openfeed::Connection.stubs(:sleep)

    assert_equal "their-access", @item.fresh_access_token
    assert_not_requested :post, TOKEN_URL
  end

  test "a refused refresh asks for sign-in" do
    stub_request(:post, TOKEN_URL).to_return(status: 400, body: { error: "invalid_grant" }.to_json)
    Provider::Openfeed::Connection.expects(:sleep).never

    assert_raises(Provider::Openfeed::AuthenticationError) { @item.fresh_access_token }
    assert_requested :post, TOKEN_URL, times: 1
    assert @item.reload.requires_update?
  end

  test "a refresh that fails for another reason leaves the connection good" do
    stub_request(:post, TOKEN_URL).to_return(status: 400, body: { error: "invalid_request" }.to_json)

    error = assert_raises(Provider::Openfeed::Error) { @item.fresh_access_token }

    assert_not_kind_of Provider::Openfeed::AuthenticationError, error
    assert @item.reload.good?
    assert_equal "test-refresh", @item.refresh_token
  end

  test "a refresh reply without an access token changes nothing" do
    stub_request(:post, TOKEN_URL).to_return(status: 200, body: { refresh_token: "r2", expires_in: 300 }.to_json)

    assert_no_changes -> { @item.reload.attributes } do
      error = assert_raises(Provider::Openfeed::Error) { @item.fresh_access_token }
      assert_equal :malformed_response, error.error_type
    end
  end

  test "a refresh that fails for a moment is tried again without holding the lock" do
    stub_request(:post, TOKEN_URL).to_return(
      { status: 503 }, { status: 200, body: { access_token: "new-access", expires_in: 300 }.to_json }
    )
    unlocked = OpenfeedItem.connection.open_transactions
    delays = []
    Provider::Openfeed::Connection.stubs(:sleep).with { |delay| delays << [ delay, OpenfeedItem.connection.open_transactions ] }

    assert_equal "new-access", @item.fresh_access_token
    assert_equal [ [ 2, unlocked ] ], delays
    assert_requested :post, TOKEN_URL, times: 2
    assert_requested :get, "https://auth.openfeed.au/.well-known/openid-configuration", times: 1
  end

  test "a refresh is tried again after a rate limit, an empty 403 or a network error" do
    [ ->(stub) { stub.to_return(status: 429) }, ->(stub) { stub.to_return(status: 403) }, ->(stub) { stub.to_timeout } ].each do |failure|
      @item.update!(access_token: nil)
      failure.call(stub_request(:post, TOKEN_URL))
        .to_return(status: 200, body: { access_token: "new-access", expires_in: 300 }.to_json)
      Provider::Openfeed::Connection.expects(:sleep).with(2).once

      assert_equal "new-access", @item.fresh_access_token
    end
  end

  test "a refresh that keeps failing gives up and leaves the connection good" do
    stub_request(:post, TOKEN_URL).to_return(status: 503)
    delays = []
    Provider::Openfeed::Connection.stubs(:sleep).with { |delay| delays << delay }
    logged = []
    Rails.logger.stubs(:error).with { |message| logged << message }

    assert_no_changes -> { @item.reload.attributes } do
      assert_raises(Provider::Openfeed::ServerError) { @item.fresh_access_token }
    end

    assert_equal [ 2, 4, 8 ], delays
    assert_equal [ "openfeed API: request failed after 3 retries: Provider::Openfeed::ServerError: openfeed server error (503)" ], logged
    assert_requested :post, TOKEN_URL, times: 4
  end

  test "uses tokens another process stored between two attempts" do
    stub_request(:post, TOKEN_URL).to_return(status: 503)
    Provider::Openfeed::Connection.stubs(:sleep).with { OpenfeedItem.find(@item.id).store_tokens!(tokens(access_token: "their-access")) }

    assert_equal "their-access", @item.fresh_access_token
    assert_requested :post, TOKEN_URL, times: 1
  end

  test "looks up openfeed's endpoints before locking the connection" do
    stub_request(:get, "https://auth.openfeed.au/.well-known/openid-configuration").to_return(status: 503)
    Provider::Openfeed::Connection.stubs(:sleep)

    queries = capture_sql_queries do
      assert_raises(Provider::Openfeed::ServerError) { @item.fresh_access_token }
    end

    assert_empty queries.grep(/FOR UPDATE/)
    assert_not_requested :post, TOKEN_URL
  end

  test "secrets are encrypted at rest" do
    skip "Active Record encryption is not configured" unless OpenfeedItem.encryption_ready?

    @item.update!(refresh_token: "test-refresh-2")

    stored = OpenfeedItem.connection.select_value(OpenfeedItem.where(id: @item.id).select(:refresh_token).to_sql)
    assert_not_equal "test-refresh-2", stored
    assert_equal "test-refresh-2", @item.reload.refresh_token
  end

  test "both private keys and the access token are encrypted at rest" do
    skip "Active Record encryption is not configured" unless OpenfeedItem.encryption_ready?

    @item.update!(access_token: "test-access")

    columns = %w[app_private_key dpop_private_key access_token]
    stored = OpenfeedItem.connection.select_one("SELECT * FROM openfeed_items WHERE id = '#{@item.id}'")
    columns.each do |column|
      # Not assert_not_includes, which would print the key when it fails
      assert_not stored[column].include?(@item.reload.public_send(column)), column
    end
  end

  test "imports with the sync's own clock" do
    sync = Sync.new
    fetched_at = Time.current
    importer_class = mock
    importer_class.expects(:new)
      .with(@item, openfeed_provider: instance_of(Provider::Openfeed), sync: sync, fetched_at: fetched_at)
      .returns(stub(import: { success: true }))

    stub_const(OpenfeedItem, :Importer, importer_class) do
      assert_equal({ success: true }, @item.import_latest_openfeed_data(sync: sync, fetched_at: fetched_at))
    end
  end

  test "an import uses the tokens a sign-in stored after the sync loaded the connection" do
    @item.store_tokens!(tokens(access_token: "old-access"))
    OpenfeedItem.find(@item.id).store_tokens!(tokens(access_token: "new-access", grant_id: "g2"))
    stub_request(:get, ACCOUNTS_URL).to_return(status: 200, body: { data: [] }.to_json)

    @item.import_latest_openfeed_data

    assert_requested :get, ACCOUNTS_URL, headers: { "Authorization" => "DPoP new-access" }, times: 1
    assert_not_requested :get, ACCOUNTS_URL, headers: { "Authorization" => "DPoP old-access" }
  end

  test "a 401 that a new token does not cure costs only the account it happened on" do
    AccountProvider.create!(account: accounts(:depository), provider: openfeed_accounts(:everyday))
    AccountProvider.create!(account: accounts(:loan), provider: openfeed_accounts(:home_loan))

    { "acc_everyday/transactions" => "transactions_failed", "acc_loan" => "account_details_failed" }.each do |path, stat|
      @item.update!(access_token: "old-access", access_token_expires_at: 5.minutes.from_now)
      stub_refresh
      stub_accounts
      stub_request(:get, /\/accounts\/#{path}(\?|\z)/).to_return(status: 401, body: { code: "unauthorized" }.to_json)
      sync = Sync.create!(syncable: @item)

      @item.import_latest_openfeed_data(sync: sync)

      failed = sync.reload.sync_stats.slice("accounts_failed", "balances_failed", "transactions_failed", "account_details_failed")
      assert_equal({ stat => 1 }, failed.select { |_, count| count.positive? })
      assert_equal "new-access", @item.reload.access_token
      assert @item.good?, path
      assert_equal [ { "transactionId" => "t1" } ], openfeed_accounts(:home_loan).reload.raw_transactions_payload
    end

    assert_equal [ { "transactionId" => "t1" } ], openfeed_accounts(:everyday).reload.raw_transactions_payload
  end

  test "a 401 whose refresh is refused stops the import and asks for sign-in" do
    @item.update!(access_token: "old-access", access_token_expires_at: 5.minutes.from_now)
    stub_request(:post, TOKEN_URL).to_return(status: 400, body: { error: "invalid_grant" }.to_json)
    stub_request(:get, ACCOUNTS_URL).to_return(status: 401)

    assert_raises(Provider::Openfeed::AuthenticationError) { @item.import_latest_openfeed_data }

    assert @item.reload.requires_update?
  end

  test "a revoked grant asks for sign-in" do
    @item.store_tokens!(tokens(access_token: "old-access"))
    stub_revoked_grant

    assert_raises(Provider::Openfeed::GrantRequiredError) { @item.import_latest_openfeed_data }

    assert @item.reload.requires_update?
  end

  test "a revoked grant does not undo a sign-in finished during the import" do
    @item.store_tokens!(tokens(access_token: "old-access"))
    stub_revoked_grant { OpenfeedItem.find(@item.id).store_tokens!(tokens(refresh_token: "r2", grant_id: "g2")) }

    assert_raises(Provider::Openfeed::GrantRequiredError) { @item.import_latest_openfeed_data }

    assert @item.reload.good?
    assert_equal %w[new-access r2 g2], [ @item.access_token, @item.refresh_token, @item.grant_id ]
  end

  test "an import without a sign-in is refused and logged" do
    @item.update!(refresh_token: nil)

    assert_difference -> { DebugLogEntry.where(provider_key: "openfeed").count }, 1 do
      error = assert_raises(StandardError) { @item.import_latest_openfeed_data }
      assert_equal I18n.t("openfeed_items.errors.provider_not_configured"), error.message
    end
  end

  test "a signed-in connection without the app's ids is not configured" do
    { app_id: "a1", client_id: "app-a1" }.each do |attribute, value|
      @item.update!(attribute => "")

      assert_nil @item.openfeed_provider
      error = assert_raises(StandardError) { @item.import_latest_openfeed_data }
      assert_equal I18n.t("openfeed_items.errors.provider_not_configured"), error.message

      @item.update!(attribute => value)
    end
  end

  test "an account that fails processing does not stop the others" do
    everyday, home_loan = openfeed_accounts(:everyday, :home_loan)
    AccountProvider.create!(account: accounts(:depository), provider: everyday)
    AccountProvider.create!(account: accounts(:loan), provider: home_loan)
    as_of = Date.new(2026, 3, 11)
    failing = mock
    failing.stubs(:process).raises(StandardError, "boom")
    processor_class = mock
    processor_class.expects(:new).with(everyday, as_of: as_of).returns(failing)
    processor_class.expects(:new).with(home_loan, as_of: as_of).returns(stub(process: { success: true }))

    results = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "openfeed").count }, 1 do
      stub_const(OpenfeedAccount, :Processor, processor_class) do
        results = @item.process_accounts(as_of: as_of)
      end
    end

    assert_equal({ everyday.id => false, home_loan.id => true }, results.to_h { |result| result.values_at(:openfeed_account_id, :success) })
  end

  test "a sync after sign-in starts at once when none is running" do
    SyncJob.stubs(:perform_later)

    assert_difference(-> { @item.syncs.count }, 1) { @item.sync_later_after_sign_in }
  end

  test "a sync after sign-in follows a running one, which may have read the old accounts" do
    running = Sync.create!(syncable: @item, status: "syncing")

    assert_no_difference(-> { @item.syncs.count }) { @item.sync_later_after_sign_in }

    assert running.reload.full_resync_requested?
  end

  test "schedules a sync for each linked account" do
    AccountProvider.create!(account: accounts(:depository), provider: openfeed_accounts(:everyday))
    parent_sync = Sync.create!(syncable: @item)
    Account.any_instance.expects(:sync_later)
      .with(parent_sync: parent_sync, window_start_date: nil, window_end_date: nil).once

    assert_equal [ { account_id: accounts(:depository).id, success: true } ], @item.schedule_account_syncs(parent_sync: parent_sync)
  end

  test "an account whose sync cannot be scheduled does not stop the others" do
    deposit, loan = accounts(:depository, :loan)
    AccountProvider.create!(account: deposit, provider: openfeed_accounts(:everyday))
    AccountProvider.create!(account: loan, provider: openfeed_accounts(:home_loan))
    Account.any_instance.stubs(:sync_later).raises(StandardError, "queue down").then.returns(nil)

    results = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "openfeed").count }, 1 do
      results = @item.schedule_account_syncs
    end

    assert_equal [ deposit.id, loan.id ].sort, results.pluck(:account_id).sort
    assert_equal [ false, true ], results.pluck(:success)
  end

  private
    def tokens(**attributes)
      Provider::Openfeed::Auth::Tokens.new(
        access_token: "new-access", expires_in: 300, refresh_token: "test-refresh", grant_id: "g1", **attributes
      )
    end

    # Both fixture accounts, each with one transaction. A later stub overrides its own URL.
    def stub_accounts
      {
        /\/accounts\z/ => %w[acc_everyday acc_loan].map { |id| { accountId: id, displayName: id } },
        /\/accounts\/\w+\z/ => {},
        /\/balance\z/ => { currency: "AUD" },
        /\/transactions\?/ => [ { transactionId: "t1" } ]
      }.each { |url, data| stub_request(:get, url).to_return(status: 200, body: { data: data }.to_json) }
    end

    # A block runs while openfeed answers
    def stub_revoked_grant
      stub_request(:get, ACCOUNTS_URL).to_return do
        yield if block_given?
        { status: 403, body: { code: "disclosure_grant_required" }.to_json }
      end
    end

    def stub_refresh(**attributes)
      stub_request(:post, TOKEN_URL).to_return(
        status: 200, body: { access_token: "new-access", expires_in: 300, **attributes }.to_json
      )
    end
end
