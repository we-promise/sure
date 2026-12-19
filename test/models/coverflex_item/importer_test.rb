# frozen_string_literal: true

require "test_helper"

class CoverflexItem::ImporterTest < ActiveSupport::TestCase
  class FakeCoverflex
    attr_reader :movement_requests

    def initialize
      @movement_requests = []
    end

    def refresh_session!
      { token: "new-access", refresh_token: "new-refresh" }.to_json
    end

    def session_blob
      refresh_session!
    end

    def history_authorized?
      false
    end

    def get_pockets
      [
        {
          id: "meal-pocket-1",
          type: "meals",
          balance: { amount: 12345, currency: "EUR" }
        },
        {
          id: "benefits-pocket-1",
          type: "benefits",
          balance: { amount: 5000, currency: "EUR" }
        }
      ]
    end

    def get_movements(pocket_id:, start_date: nil)
      @movement_requests << { pocket_id: pocket_id, start_date: start_date }
      raise "unexpected pocket" unless pocket_id == "meal-pocket-1"

      [
        {
          id: "purchase-1",
          status: "confirmed",
          is_debit: true,
          amount: { amount: 1250, currency: "EUR" },
          executed_at: "2026-12-01T10:00:00Z",
          description: "Lunch"
        }
      ]
    end
  end

  class FakeHistoryCoverflex < FakeCoverflex
    attr_reader :history_requests
    attr_accessor :requires_verification

    def initialize
      super
      @history_requests = []
      @history_backfill = true
      @authorized = true
    end

    def history_authorized?
      @authorized
    end

    def history_backfill_pending?
      @history_backfill
    end

    def complete_history_backfill!
      @history_backfill = false
    end

    def session_blob
      { token: "new-access", refresh_token: "new-refresh", history_backfill_pending: @history_backfill }.to_json
    end

    def get_history_movements(pocket_id:, start_date: nil)
      @history_requests << { pocket_id: pocket_id, start_date: start_date }
      if requires_verification
        @authorized = false
        raise Provider::Coverflex::HistoryVerificationRequiredError, "History needs verification"
      end

      [ { id: "historic-purchase", executed_at: "2024-01-01T10:00:00Z", status: "confirmed" } ]
    end
  end

  setup do
    @item = CoverflexItem.create!(
      family: families(:empty),
      name: "Work meal wallet",
      email: "person@example.com",
      session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json
    )
  end

  test "imports only meal pockets and persists the returned token rotation" do
    provider = FakeCoverflex.new
    result = CoverflexItem::Importer.new(@item, provider: provider).import

    assert result[:success]
    assert_equal 1, result[:accounts_created]
    assert_equal 1, result[:transactions_imported]
    assert_equal [ "meal-pocket-1" ], @item.coverflex_accounts.pluck(:account_id)

    account = @item.coverflex_accounts.sole
    assert_equal "Work meal wallet", account.name
    assert_equal "EUR", account.currency
    assert_equal BigDecimal("123.45"), account.current_balance
    assert_equal "purchase-1", account.raw_transactions_payload.sole["id"]
    assert_equal "new-refresh", JSON.parse(@item.reload.session_blob)["refresh_token"]
    assert_equal [ { pocket_id: "meal-pocket-1", start_date: nil } ], provider.movement_requests
  end

  test "fails the sync without processing a linked pocket missing from the response" do
    missing = @item.coverflex_accounts.create!(
      account_id: "missing-pocket", name: "Old wallet", currency: "EUR", current_balance: 80
    )
    account = Account.create!(
      family: @item.family, name: "Old wallet", accountable: Depository.new(subtype: "checking"),
      balance: 80, currency: "EUR"
    )
    link = AccountProvider.create!(account: account, provider: missing)
    @item.stubs(:coverflex_provider).returns(FakeCoverflex.new)
    @item.expects(:process_accounts).never
    sync = @item.syncs.create!

    assert_raises(ProviderItem::Syncer::SafeSyncError) { CoverflexItem::Syncer.new(@item).perform_sync(sync) }

    incident = DebugLogEntry.find_by!(message: "Coverflex meal pocket missing from provider response")
    assert_equal link.id, incident.account_provider_id
    assert_equal "new-refresh", JSON.parse(@item.reload.session_blob)["refresh_token"]
    assert_equal BigDecimal("80"), missing.reload.current_balance
    assert_not @item.coverflex_accounts.exists?(account_id: "meal-pocket-1")
  end

  test "does not fail when a missing pocket is linked only to a disabled account" do
    missing = @item.coverflex_accounts.create!(
      account_id: "missing-pocket", name: "Old wallet", currency: "EUR", current_balance: 80
    )
    account = Account.create!(
      family: @item.family, name: "Old wallet", accountable: Depository.new(subtype: "checking"),
      balance: 80, currency: "EUR"
    )
    AccountProvider.create!(account: account, provider: missing)
    account.disable!

    result = CoverflexItem::Importer.new(@item, provider: FakeCoverflex.new).import

    assert result[:success]
    assert_equal BigDecimal("80"), missing.reload.current_balance
    assert @item.coverflex_accounts.exists?(account_id: "meal-pocket-1")
  end

  test "fails when the response has no meal pockets but a linked account exists" do
    missing = @item.coverflex_accounts.create!(
      account_id: "missing-pocket", name: "Old wallet", currency: "EUR", current_balance: 80
    )
    account = Account.create!(
      family: @item.family, name: "Old wallet", accountable: Depository.new(subtype: "checking"),
      balance: 80, currency: "EUR"
    )
    AccountProvider.create!(account: account, provider: missing)
    provider = FakeCoverflex.new
    provider.stubs(:get_pockets).returns([])

    assert_raises(Provider::Coverflex::MalformedResponseError) do
      CoverflexItem::Importer.new(@item, provider: provider).import
    end
  end

  test "rejects a movement without an ID instead of dropping it from the snapshot" do
    provider = FakeCoverflex.new
    provider.stubs(:get_movements).returns([ { status: "confirmed" } ])

    assert_raises(Provider::Coverflex::MalformedResponseError) do
      CoverflexItem::Importer.new(@item, provider: provider).import
    end

    assert_empty @item.coverflex_accounts.reload
  end

  test "hides missing unlinked pockets from setup and restores them on a later successful fetch" do
    missing = @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1", name: "Meals", currency: "EUR", current_balance: 80,
      raw_transactions_payload: [ { id: "older-purchase" } ]
    )
    missing.update_sync_metadata!("movements_fetched_on" => "2026-11-01")
    provider = FakeCoverflex.new
    provider.stubs(:get_pockets).returns([])

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert missing.reload.missing_from_provider?
    assert DebugLogEntry.exists?(message: "Coverflex meal pocket missing from provider response")
    flow = CoverflexItem::AccountFlow.new(family: @item.family, item: @item)
    assert_empty flow.unlinked_provider_accounts
    assert_equal :empty, flow.select_accounts_result(accountable_type: "Depository").status
    result = flow.complete_setup!(account_types: { missing.id => "Depository" }, account_subtypes: {})
    assert_equal 0, result.created_count
    assert_equal 1, result.skipped_count

    provider.unstub(:get_pockets)
    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_not missing.reload.missing_from_provider?
    assert_equal Date.new(2026, 10, 25), provider.movement_requests.last[:start_date]
    assert_equal [ missing.id ], flow.unlinked_provider_accounts.map(&:id)
  end

  test "uses each pocket's successful fetch date for both movement endpoints" do
    account = @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1", name: "Meals", currency: "EUR", current_balance: 80,
      raw_transactions_payload: [ { id: "older-purchase" } ]
    )
    account.update_sync_metadata!("movements_fetched_on" => "2026-11-01")
    provider = FakeHistoryCoverflex.new
    provider.complete_history_backfill!
    @item.stubs(:last_synced_at).returns(Time.zone.parse("2026-12-06 12:00"))

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_equal Date.new(2026, 10, 25), provider.movement_requests.sole[:start_date]
    assert_equal Date.new(2026, 10, 25), provider.history_requests.sole[:start_date]
    assert_equal Date.current, account.reload.movements_fetched_on
  end

  test "does not advance coverage when an explicit start date leaves a gap" do
    account = @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1", name: "Meals", currency: "EUR", current_balance: 80
    )
    account.update_sync_metadata!("movements_fetched_on" => "2026-11-01")

    CoverflexItem::Importer.new(@item, provider: FakeCoverflex.new, sync_start_date: Date.new(2026, 12, 1)).import

    assert_equal Date.new(2026, 11, 1), account.reload.movements_fetched_on
  end

  test "rejects non-finite pocket balances without persisting an account" do
    provider = FakeCoverflex.new
    provider.stubs(:get_pockets).returns([
      { id: "meal-pocket-1", type: "meals", balance: { amount: "NaN", currency: "EUR" } }
    ])

    assert_raises(Provider::Coverflex::MalformedResponseError) do
      CoverflexItem::Importer.new(@item, provider: provider).import
    end
    assert_empty @item.coverflex_accounts.reload
  end

  test "preserves an existing wallet balance when the provider sends a non-finite value" do
    account = @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1", name: "Meals", currency: "EUR", current_balance: 80
    )
    provider = FakeCoverflex.new
    provider.stubs(:get_pockets).returns([
      { id: "meal-pocket-1", type: "meals", balance: { amount: "Infinity", currency: "EUR" } }
    ])

    assert_raises(Provider::Coverflex::MalformedResponseError) do
      CoverflexItem::Importer.new(@item, provider: provider).import
    end
    assert_equal BigDecimal("80"), account.reload.current_balance
  end

  test "fetches the full movement history for a legacy pocket without coverage metadata" do
    @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1", name: "Meals", currency: "EUR", current_balance: 80,
      raw_transactions_payload: [ { id: "older-purchase" } ]
    )
    @item.stubs(:last_synced_at).returns(Time.zone.parse("2026-12-06 12:00"))
    provider = FakeCoverflex.new

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_nil provider.movement_requests.sole[:start_date]
  end

  test "keeps rotated tokens and releases the session lock after a later request fails" do
    provider = FakeCoverflex.new
    provider.stubs(:get_pockets).raises(Provider::Coverflex::TransientError, "temporary failure")

    assert_raises(Provider::Coverflex::TransientError) do
      CoverflexItem::Importer.new(@item, provider: provider).import
    end

    assert_equal "new-refresh", JSON.parse(@item.reload.session_blob)["refresh_token"]
    assert @item.with_session_lock(wait: false) { true }
  end

  test "uses the localized connection name once for an unnamed meal pocket" do
    [ :en, :"pt-PT" ].each do |locale|
      @item.update!(name: I18n.t("coverflex_items.default_connection_name", locale: locale))

      CoverflexItem::Importer.new(@item, provider: FakeCoverflex.new).import

      assert_equal @item.name, @item.coverflex_accounts.sole.name
    end
  end

  test "prefers the name supplied by Coverflex over the connection name" do
    provider = FakeCoverflex.new
    provider.stubs(:get_pockets).returns([
      {
        id: "meal-pocket-1", type: "meals", name: "Employer meal wallet",
        balance: { amount: 12345, currency: "EUR" }
      }
    ])

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_equal "Employer meal wallet", @item.coverflex_accounts.sole.name
  end

  test "merges fresh movements with the existing snapshot by stable movement ID" do
    account = @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1",
      name: "Meal wallet",
      currency: "EUR",
      current_balance: 100,
      raw_transactions_payload: [
        { id: "older-purchase", description: "Older lunch" },
        { id: "purchase-1", status: "pending" }
      ]
    )

    CoverflexItem::Importer.new(@item, provider: FakeCoverflex.new).import

    movements = account.reload.raw_transactions_payload
    assert_equal %w[older-purchase purchase-1], movements.map { |movement| movement["id"] }.sort
    assert_equal "confirmed", movements.find { |movement| movement["id"] == "purchase-1" }["status"]
  end

  test "uses the pocket's last fetch with overlap and preserves older movements" do
    account = @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1",
      name: "Meal wallet",
      currency: "EUR",
      current_balance: 100,
      raw_transactions_payload: [ { id: "older-purchase", description: "Older lunch" } ]
    )
    account.update_sync_metadata!("movements_fetched_on" => "2026-12-04")
    provider = FakeCoverflex.new

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_equal Date.new(2026, 11, 27), provider.movement_requests.sole[:start_date]
    assert_equal %w[older-purchase purchase-1], account.reload.raw_transactions_payload.map { |movement| movement["id"] }.sort
  end

  test "fetches the full history for a new pocket despite an earlier item sync" do
    @item.stubs(:last_synced_at).returns(Time.zone.parse("2026-12-04 12:00"))
    provider = FakeCoverflex.new

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_nil provider.movement_requests.sole[:start_date]
  end

  test "fetches the full history when an existing pocket has no saved movements" do
    @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1",
      name: "Meal wallet",
      currency: "EUR",
      current_balance: 100,
      raw_transactions_payload: []
    )
    @item.stubs(:last_synced_at).returns(Time.zone.parse("2026-12-04 12:00"))
    provider = FakeCoverflex.new

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_nil provider.movement_requests.sole[:start_date]
  end

  test "honors an explicit sync start date" do
    @item.stubs(:last_synced_at).returns(Time.zone.parse("2026-12-04 12:00"))
    provider = FakeCoverflex.new
    @item.stubs(:coverflex_provider).returns(provider)

    @item.import_latest_coverflex_data(sync_start_date: Date.new(2025, 1, 1))

    assert_equal Date.new(2025, 1, 1), provider.movement_requests.sole[:start_date]
  end

  test "backfills older history despite the recent sync date then uses the incremental window" do
    account = @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1", name: "Meal wallet", currency: "EUR", current_balance: 100,
      raw_transactions_payload: [ { id: "existing-purchase" } ]
    )
    account.update_sync_metadata!("movements_fetched_on" => "2026-12-04")
    provider = FakeHistoryCoverflex.new

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_nil provider.history_requests.sole[:start_date]
    assert_equal %w[existing-purchase historic-purchase purchase-1], account.reload.raw_transactions_payload.map { |m| m["id"] }.sort
    assert_not JSON.parse(@item.session_blob)["history_backfill_pending"]

    CoverflexItem::Importer.new(@item, provider: provider).import

    assert_equal Date.current - 7, provider.history_requests.last[:start_date]
  end

  test "keeps recent sync working when history authorization expires and records the incident" do
    provider = FakeHistoryCoverflex.new
    provider.requires_verification = true

    assert_difference "DebugLogEntry.count", 1 do
      result = CoverflexItem::Importer.new(@item, provider: provider).import
      assert result[:success]
    end

    assert @item.good?
    assert_equal "purchase-1", @item.coverflex_accounts.sole.raw_transactions_payload.sole["id"]
    assert JSON.parse(@item.session_blob)["history_backfill_pending"]
    assert_equal "warn", DebugLogEntry.order(:created_at).last.level
  end
end
