require "test_helper"

class TradeRepublicItemImporterTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = trade_republic_items(:configured_item)
    @item.trade_republic_accounts.destroy_all
  end

  test "import creates trade_republic_account with exact decimal balances" do
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE9999", "currency" => "EUR" },
      "cash" => { "amount" => "250.55", "currency" => "EUR" },
      "positions" => [
        { "isin" => "US0378331005", "name" => "Apple Inc.", "quantity" => "13.439945", "price" => "183.94", "average_cost" => "150.10" }
      ],
      "events" => [],
      "newest_event_id" => "evt_2",
      "warnings" => []
    ))

    result = TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal true, result[:success]
    assert_equal 0, result[:detail_backfill_count]

    account = @item.trade_republic_accounts.find_by(trade_republic_account_id: "DE9999")
    assert_not_nil account

    expected_portfolio = BigDecimal("13.439945") * BigDecimal("183.94")
    assert_equal expected_portfolio.round(4), account.current_balance
    assert_equal BigDecimal("0"), account.cash_balance
    cash_account = @item.trade_republic_accounts.find_by(kind: "cash")
    assert_equal BigDecimal("250.55"), cash_account.current_balance
    assert_equal BigDecimal("250.55"), cash_account.cash_balance
    assert_equal 1, account.raw_positions_payload.size
  end

  test "import falls back to the cash currency when account metadata has none" do
    @item.update!(currency: "SEK")

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE9994" },
      "cash" => { "amount" => "10", "currency" => "EUR" },
      "positions" => [ { "isin" => "US0378331005", "name" => "Apple Inc.", "quantity" => "2", "price" => "100" } ],
      "events" => [],
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal "EUR", @item.trade_republic_accounts.find_by(kind: "cash").currency
    assert_equal "EUR", @item.trade_republic_accounts.find_by(kind: "portfolio").currency
    assert_equal "EUR", @item.reload.currency
  end

  test "import keeps the stored item currency when the cash fetch failed" do
    @item.update!(currency: "SEK")

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "partial",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE9993" },
      "cash" => nil,
      "positions" => [],
      "events" => [],
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal "SEK", @item.reload.currency
    assert_equal "SEK", @item.trade_republic_accounts.find_by(kind: "cash").currency
  end

  test "import stores the refreshed cookies while the session it started with is current" do
    @item.update_columns(session_blob: "# A")
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(ok_sync("session_txt" => "# A2")))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal "# A2", @item.reload.session_blob
  end

  test "import keeps a session that a login stored while the sync ran, and still saves the rest" do
    @item.update_columns(session_blob: "# A")
    provider = mock("trade_republic_provider")
    provider.expects(:sync).with { TradeRepublicItem.find(@item.id).update_columns(session_blob: "# B"); true }
      .returns(client_result(ok_sync("session_txt" => "# A2")))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal "# B", @item.reload.session_blob
    assert_not_nil @item.trade_republic_accounts.find_by(trade_republic_account_id: "DE9998")
  end

  test "an expired old session reported after a login replaced it does not flag the new one" do
    @item.update_columns(session_blob: "# A")
    provider = mock("trade_republic_provider")
    provider.expects(:sync).with { TradeRepublicItem.find(@item.id).update_columns(session_blob: "# B"); true }
      .returns(client_result("status" => "session_expired"))

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) do
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    assert_not_predicate @item.reload, :requires_update?
    assert_equal "# B", @item.session_blob
  end

  test "a login stored during the PEA whole-timeline fetch keeps its session" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio", trade_republic_account_id: "CTO-SEC", name: "Portfolio", currency: "EUR",
      raw_timeline_payload: [ { "id" => "evt_old", "timestamp" => "2026-10-01T10:00:00Z", "category" => "orderExecution" } ]
    )
    @item.update_columns(session_blob: "# A", newest_event_id: "evt_old")

    provider = mock("trade_republic_provider")
    backfill = sequence("pea_backfill_during_login")
    provider.expects(:sync).with { |args| args[:session_txt] == "# A" }
      .in_sequence(backfill).returns(client_result(pea_sync_data("events" => [], "session_txt" => "# A2")))
    provider.expects(:sync).with { |args| args[:session_txt] == "# A2" && TradeRepublicItem.find(@item.id).update_columns(session_blob: "# B") }
      .in_sequence(backfill).returns(client_result(pea_sync_data("session_txt" => "# A3")))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal "# B", @item.reload.session_blob
    assert_not_nil @item.trade_republic_accounts.find_by(kind: "pea").timeline_backfilled_at
  end

  test "import creates a Crypto account valued at the crypto positions" do
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "account" => { "brokerage_account_id" => "DE9997", "currency" => "EUR" },
      "cash" => { "amount" => "10", "currency" => "EUR" },
      "positions" => [
        { "isin" => "US0378331005", "name" => "Apple Inc.", "category" => "brokerage", "quantity" => "2", "price" => "100" },
        { "isin" => "XF000BTC0017", "name" => "Bitcoin", "category" => "crypto_wallet", "quantity" => "0.001", "price" => "70000" }
      ],
      "events" => [],
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    crypto = @item.trade_republic_accounts.find_by(kind: "crypto")
    assert_equal "crypto:DE9997", crypto.trade_republic_account_id
    assert_equal BigDecimal("70"), crypto.current_balance
    assert_equal BigDecimal("270"), @item.trade_republic_accounts.find_by(kind: "portfolio").current_balance
  end

  test "import creates no Crypto account without crypto" do
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "account" => { "brokerage_account_id" => "DE9996", "currency" => "EUR" },
      "cash" => { "amount" => "10", "currency" => "EUR" },
      "positions" => [ { "isin" => "US0378331005", "name" => "Apple Inc.", "quantity" => "2", "price" => "100" } ],
      "events" => [],
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_not @item.trade_republic_accounts.exists?(kind: "crypto")
  end

  test "cash balance keeps funds reserved for open orders" do
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE9998", "currency" => "EUR" },
      "cash" => { "amount" => "1145.19", "available_amount" => "777.19", "currency" => "EUR" },
      "positions" => [],
      "events" => [],
      "newest_event_id" => nil,
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    cash_account = @item.trade_republic_accounts.find_by(kind: "cash")
    assert_equal BigDecimal("1145.19"), cash_account.current_balance
    assert_equal BigDecimal("1145.19"), cash_account.cash_balance
  end

  test "repeated sync updates the same account row and stays idempotent" do
    provider_payload = lambda {
      client_result(
        "status" => "ok",
        "session_txt" => "# refreshed cookies",
        "account" => { "brokerage_account_id" => "DE1111", "currency" => "EUR" },
        "cash" => { "amount" => "100.00", "currency" => "EUR" },
        "positions" => [],
        "events" => [ { "id" => "evt_9", "timestamp" => "2026-08-01T12:00:00.000Z", "category" => "orderExecution" } ],
        "newest_event_id" => "evt_9",
        "warnings" => []
      )
    }

    provider = mock("trade_republic_provider")
    provider.expects(:sync).twice.returns(provider_payload.call)

    TradeRepublicItem::Importer.new(@item, provider: provider).import
    state_after_first_sync = @item.trade_republic_accounts.order(:kind).map do |account|
      [ account.kind, account.trade_republic_account_id, account.current_balance.to_s, account.cash_balance.to_s, account.raw_positions_payload, account.raw_timeline_payload ]
    end
    TradeRepublicItem::Importer.new(@item, provider: provider).import
    state_after_second_sync = @item.reload.trade_republic_accounts.order(:kind).map do |account|
      [ account.kind, account.trade_republic_account_id, account.current_balance.to_s, account.cash_balance.to_s, account.raw_positions_payload, account.raw_timeline_payload ]
    end

    assert_equal 1, @item.trade_republic_accounts.where(kind: "portfolio").count
    assert_equal 1, @item.trade_republic_accounts.where(kind: "cash").count
    assert_equal "evt_9", @item.reload.newest_event_id
    assert_equal state_after_first_sync, state_after_second_sync
  end

  test "preserves and recovers timeline events when the provider returns an empty delta" do
    @item.trade_republic_accounts.destroy_all
    account = @item.trade_republic_accounts.create!(
      name: "Existing",
      trade_republic_account_id: "DE4444",
      currency: "EUR",
      raw_timeline_payload: [ { "id" => "evt_old", "category" => "PAYMENT_RECEIVED" } ]
    )
    @item.update!(newest_event_id: "evt_old")

    provider = mock("trade_republic_provider")
    provider.expects(:sync).with { |args| args[:known_newest_event_id] == "evt_old" }.returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE4444", "currency" => "EUR" },
      "cash" => { "amount" => "1", "currency" => "EUR" },
      "positions" => [],
      "events" => [],
      "newest_event_id" => "evt_old",
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import
    assert_equal [ "evt_old" ], account.reload.raw_timeline_payload.map { |event| event["id"] }

    @item.update!(newest_event_id: "evt_missing")
    provider.expects(:sync).with { |args| args[:known_newest_event_id] == "evt_missing" }.returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE4444", "currency" => "EUR" },
      "cash" => { "amount" => "1", "currency" => "EUR" },
      "positions" => [],
      "events" => [ { "id" => "evt_recovered", "category" => "PAYMENT_RECEIVED" } ],
      "newest_event_id" => "evt_recovered",
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import
    assert_equal %w[evt_old evt_recovered], account.reload.raw_timeline_payload.map { |event| event["id"] }
  end

  test "passes the stored timeline cursors and persists the returned ones" do
    stored = { "timelineTransactions" => { "newest_event_id" => "evt_old", "backfill_cursor" => "page-9" } }
    @item.update!(timeline_cursors: stored)
    returned = { "timelineTransactions" => { "newest_event_id" => "evt_new", "backfill_cursor" => "page-11" } }

    provider = mock("trade_republic_provider")
    provider.expects(:sync).with { |args| args[:timeline_cursors] == stored }.returns(timeline_cursor_result(returned))

    result = TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal returned, @item.reload.timeline_cursors
    assert_equal 1, result[:timeline_backfill_count]
  end

  test "clears the backfill once the client reports it finished" do
    @item.update!(timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "evt_old", "backfill_cursor" => "page-9" } })

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(timeline_cursor_result({}))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal({}, @item.reload.timeline_cursors)
  end

  test "keeps the timeline cursors when the timeline fetch fails" do
    stored = { "timelineTransactions" => { "newest_event_id" => "evt_old", "backfill_cursor" => "page-9" } }
    @item.update!(timeline_cursors: stored)

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(timeline_cursor_result(
      {},
      "domain_statuses" => { "account_metadata" => "success", "cash" => "success", "portfolio" => "success", "timeline" => "failed", "instrument_metadata" => "success" }
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal stored, @item.reload.timeline_cursors
  end

  test "keeps the timeline cursors when the result has none" do
    stored = { "timelineTransactions" => { "newest_event_id" => "evt_old", "backfill_cursor" => "page-9" } }
    @item.update!(timeline_cursors: stored)

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(timeline_cursor_result(nil))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal stored, @item.reload.timeline_cursors
  end

  test "drops the timeline cursors when a full timeline fetch is forced" do
    @item.trade_republic_accounts.create!(kind: "portfolio", name: "Portfolio", trade_republic_account_id: "DE-CURSOR", currency: "EUR")
    @item.update!(newest_event_id: "evt_old", timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "evt_old" } })

    provider = mock("trade_republic_provider")
    provider.expects(:sync).with { |args| args[:known_newest_event_id].nil? && args[:timeline_cursors] == {} }.returns(timeline_cursor_result({}))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal({}, @item.reload.timeline_cursors)
  end

  test "stops the history backfill once the stored timeline is full" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-CURSOR",
      currency: "EUR",
      raw_timeline_payload: [
        { "id" => "evt_2", "timestamp" => "2026-08-02", "category" => "PAYMENT_RECEIVED" },
        { "id" => "evt_3", "timestamp" => "2026-08-03", "category" => "PAYMENT_RECEIVED" }
      ]
    )
    @item.update!(newest_event_id: "evt_3", timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "evt_3", "backfill_cursor" => "page-9" } })
    gap = { "newest_event_id" => "act_9", "backfill_cursor" => "act-page-2", "backfill_stop_event_id" => "act_1" }
    returned = {
      "timelineTransactions" => { "newest_event_id" => "evt_3", "backfill_cursor" => "page-10", "backfill_failures" => 1 },
      "timelineActivityLog" => gap
    }

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(timeline_cursor_result(
      returned,
      "events" => [ { "id" => "evt_1", "timestamp" => "2026-08-01", "category" => "PAYMENT_RECEIVED" } ]
    ))

    with_max_timeline_events(2) do
      DebugLogEntry.expects(:capture).with { |args| args[:message] == "Trade Republic sync warning: timeline history exceeds 2 events; older history is not imported" }
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    # The activity log's gap backfill fetches newer events and keeps running.
    assert_equal({ "timelineTransactions" => { "newest_event_id" => "evt_3" }, "timelineActivityLog" => gap }, @item.reload.timeline_cursors)
  end

  test "stops the history backfill when the cap drops a fetched event without an id" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-CURSOR",
      currency: "EUR",
      raw_timeline_payload: [
        { "id" => "evt_2", "timestamp" => "2026-08-02", "category" => "PAYMENT_RECEIVED" },
        { "id" => "evt_3", "timestamp" => "2026-08-03", "category" => "PAYMENT_RECEIVED" }
      ]
    )
    returned = { "timelineTransactions" => { "newest_event_id" => "evt_3", "backfill_cursor" => "page-10" } }

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(timeline_cursor_result(
      returned,
      "events" => [ { "timestamp" => "2026-08-01", "category" => "PAYMENT_RECEIVED", "title" => "Card" } ]
    ))

    with_max_timeline_events(2) do
      DebugLogEntry.expects(:capture).with { |args| args[:message] == "Trade Republic sync warning: timeline history exceeds 2 events; older history is not imported" }
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    assert_equal({ "timelineTransactions" => { "newest_event_id" => "evt_3" } }, @item.reload.timeline_cursors)
  end

  test "keeps the history backfill when a stored event without an id falls off the cap" do
    stored = { "timestamp" => "2026-08-01", "category" => "PAYMENT_RECEIVED", "title" => "Card" }
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-CURSOR",
      currency: "EUR",
      raw_timeline_payload: [ stored, { "id" => "evt_2", "timestamp" => "2026-08-02", "category" => "PAYMENT_RECEIVED" } ]
    )
    returned = { "timelineTransactions" => { "newest_event_id" => "evt_3", "backfill_cursor" => "page-10" } }

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(timeline_cursor_result(
      returned,
      "events" => [ stored, { "id" => "evt_3", "timestamp" => "2026-08-03", "category" => "PAYMENT_RECEIVED" } ]
    ))

    with_max_timeline_events(2) do
      DebugLogEntry.expects(:capture).never
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    assert_equal returned, @item.reload.timeline_cursors
  end

  test "stops the history backfill only for the topic whose fetched events fall off the cap" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-CURSOR",
      currency: "EUR",
      raw_timeline_payload: [
        { "id" => "evt_2", "timestamp" => "2026-08-02", "category" => "PAYMENT_RECEIVED" },
        { "id" => "evt_3", "timestamp" => "2026-08-03", "category" => "PAYMENT_RECEIVED" }
      ]
    )
    activity = { "newest_event_id" => "act_9", "backfill_cursor" => "act-page-10" }
    returned = {
      "timelineTransactions" => { "newest_event_id" => "evt_3", "backfill_cursor" => "page-10" },
      "timelineActivityLog" => activity
    }

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(timeline_cursor_result(
      returned,
      "events" => [ { "id" => "evt_1", "timestamp" => "2026-08-01", "category" => "PAYMENT_RECEIVED" } ],
      "timeline_topic_event_ids" => { "timelineTransactions" => [ "evt_1" ], "timelineActivityLog" => [] }
    ))

    with_max_timeline_events(2) do
      DebugLogEntry.expects(:capture).with { |args| args[:message] == "Trade Republic sync warning: timeline history exceeds 2 events; older history is not imported" }
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    # The activity log's older events may still fit, so its backfill keeps running.
    assert_equal({ "timelineTransactions" => { "newest_event_id" => "evt_3" }, "timelineActivityLog" => activity }, @item.reload.timeline_cursors)
  end

  test "events needing detail enrichment include dividends without details" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-DIVIDEND",
      currency: "EUR",
      raw_timeline_payload: [
        {
          "id" => "dividend-missing",
          "timestamp" => "2024-12-27T14:58:41Z",
          "eventType" => "SSP_CORPORATE_ACTION_CASH",
          "category" => "DIVIDEND",
          "status" => "EXECUTED",
          "detail" => { "amount" => 4.3, "currency" => "EUR" }
        },
        {
          "id" => "dividend-complete",
          "timestamp" => "2024-12-28T10:00:00Z",
          "eventType" => "SSP_CORPORATE_ACTION_CASH",
          "category" => "DIVIDEND",
          "status" => "EXECUTED",
          "detail" => { "isin" => "US0378331005", "amount" => 4.3, "currency" => "EUR" }
        }
      ]
    )

    enrich_ids = TradeRepublicItem::Importer.new(@item, provider: mock("provider"))
      .send(:events_needing_detail_enrichment)
      .map { |event| event["id"] || event[:id] }

    assert_equal [ "dividend-missing" ], enrich_ids
  end

  test "keeps the history backfill when only stored events fall off the cap" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-CURSOR",
      currency: "EUR",
      raw_timeline_payload: [
        { "id" => "evt_1", "timestamp" => "2026-08-01", "category" => "PAYMENT_RECEIVED" },
        { "id" => "evt_2", "timestamp" => "2026-08-02", "category" => "PAYMENT_RECEIVED" }
      ]
    )
    returned = { "timelineTransactions" => { "newest_event_id" => "evt_3", "backfill_cursor" => "page-10" } }

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(timeline_cursor_result(
      returned,
      "events" => [ { "id" => "evt_3", "timestamp" => "2026-08-03", "category" => "PAYMENT_RECEIVED" } ]
    ))

    with_max_timeline_events(2) do
      DebugLogEntry.expects(:capture).never
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    assert_equal returned, @item.reload.timeline_cursors
  end

  test "session expiry marks item requires_update and preserves stored payloads" do
    @item.trade_republic_accounts.create!(
      name: "Existing",
      trade_republic_account_id: "DE2222",
      currency: "EUR",
      current_balance: BigDecimal("42.00"),
      cash_balance: BigDecimal("7.00"),
      raw_positions_payload: [ { "isin" => "XX", "quantity" => "1", "price" => "1" } ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "session_expired"
    ))

    error = assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) do
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    assert_match(/expired/i, error.message)
    assert @item.reload.requires_update?

    account = @item.trade_republic_accounts.find_by(trade_republic_account_id: "DE2222")
    assert_not_nil account.raw_positions_payload.first
    assert_equal BigDecimal("42.00"), account.current_balance
  end

  test "provider failure propagates without touching existing payloads" do
    @item.trade_republic_accounts.create!(
      name: "Existing",
      trade_republic_account_id: "DE3333",
      currency: "EUR",
      current_balance: BigDecimal("99.00"),
      cash_balance: BigDecimal("5.00"),
      raw_positions_payload: [ { "isin" => "KEEP", "quantity" => "2", "price" => "3" } ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).raises(Provider::TradeRepublicClient::ProviderUnavailable, "network down")

    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) do
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    account = @item.trade_republic_accounts.find_by(trade_republic_account_id: "DE3333")
    assert_equal [ { "isin" => "KEEP", "quantity" => "2", "price" => "3" } ], account.reload.raw_positions_payload
    assert_equal BigDecimal("99.00"), account.current_balance
  end

  test "ignores malformed timeline elements without breaking quality summaries" do
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE-MALFORMED", "currency" => "EUR" },
      "cash" => { "amount" => "1", "currency" => "EUR" },
      "positions" => [],
      "events" => [ "unexpected-event", { "id" => "known", "category" => "PAYMENT_RECEIVED" } ],
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal 1, @item.reload.data_quality_summary[:events]
    assert_equal 0, @item.data_quality_summary[:unknown_events]
  end

  test "unpriced positions preserve the last known portfolio balance" do
    portfolio = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Existing portfolio",
      currency: "EUR",
      trade_republic_account_id: "DE5555",
      current_balance: BigDecimal("1234.56"),
      raw_positions_payload: [ { "isin" => "KEEP", "quantity" => "2", "price" => "617.28" } ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE5555", "currency" => "EUR" },
      "cash" => { "amount" => "0", "currency" => "EUR" },
      "positions" => [ { "isin" => "KEEP", "quantity" => "2" } ],
      "events" => [],
      "warnings" => [ "price unavailable for KEEP" ]
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal BigDecimal("1234.56"), portfolio.reload.current_balance
    assert_equal false, portfolio.holdings_snapshot_complete?
    assert_equal "617.28", portfolio.raw_positions_payload.first["price"]
  end

  test "non-finite position prices preserve the last known portfolio balance" do
    portfolio = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Existing portfolio",
      currency: "EUR",
      trade_republic_account_id: "DE5555",
      current_balance: BigDecimal("1234.56"),
      raw_positions_payload: [ { "isin" => "KEEP", "quantity" => "2", "price" => "617.28" } ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE5555", "currency" => "EUR" },
      "cash" => { "amount" => "0", "currency" => "EUR" },
      "positions" => [ { "isin" => "KEEP", "quantity" => "2", "price" => "NaN" } ],
      "events" => [],
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal BigDecimal("1234.56"), portfolio.reload.current_balance
  end

  test "cash success with timeline failure updates cash but preserves timeline and cursor" do
    portfolio = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      trade_republic_account_id: "DE-DOMAIN",
      currency: "EUR",
      raw_timeline_payload: [ { "id" => "old-event" } ]
    )
    cash = @item.trade_republic_accounts.create!(
      kind: "cash",
      trade_republic_account_id: "cash:DE-DOMAIN",
      currency: "EUR",
      current_balance: BigDecimal("10.00"),
      cash_balance: BigDecimal("10.00"),
      raw_timeline_payload: [ { "id" => "old-event" } ]
    )
    @item.update!(newest_event_id: "old-event")

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "partial",
      "domain_statuses" => { "account_metadata" => "success", "cash" => "success", "portfolio" => "success", "timeline" => "failed", "instrument_metadata" => "success" },
      "account" => { "brokerage_account_id" => "DE-DOMAIN", "currency" => "EUR" },
      "cash" => { "amount" => "99.99", "currency" => "EUR" },
      "positions" => [],
      "events" => [ { "id" => "new-event" } ],
      "newest_event_id" => "new-event",
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal BigDecimal("99.99"), cash.reload.current_balance
    assert_equal [ "old-event" ], portfolio.reload.raw_timeline_payload.map { |event| event["id"] }
    assert_equal "old-event", @item.reload.newest_event_id
  end

  test "portfolio success with cash failure updates holdings snapshot but preserves cash" do
    portfolio = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      trade_republic_account_id: "DE-PORTFOLIO",
      currency: "EUR",
      current_balance: BigDecimal("10.00"),
      raw_positions_payload: [ { "isin" => "OLD", "quantity" => "1", "price" => "10" } ]
    )
    cash = @item.trade_republic_accounts.create!(
      kind: "cash",
      trade_republic_account_id: "cash:DE-PORTFOLIO",
      currency: "EUR",
      current_balance: BigDecimal("42.00"),
      cash_balance: BigDecimal("42.00")
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "partial",
      "domain_statuses" => { "account_metadata" => "success", "cash" => "failed", "portfolio" => "success", "timeline" => "success", "instrument_metadata" => "success" },
      "account" => { "brokerage_account_id" => "DE-PORTFOLIO", "currency" => "EUR" },
      "positions" => [ { "isin" => "NEW", "quantity" => "2", "price" => "20" } ],
      "events" => [],
      "newest_event_id" => "event-1",
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal [ "NEW" ], portfolio.reload.raw_positions_payload.map { |position| position["isin"] }
    assert_equal BigDecimal("42.00"), cash.reload.current_balance
  end

  test "malformed domain status never treats missing cash as an empty successful snapshot" do
    cash = @item.trade_republic_accounts.create!(
      kind: "cash",
      trade_republic_account_id: "cash:DE-MALFORMED",
      currency: "EUR",
      current_balance: BigDecimal("42.00"),
      cash_balance: BigDecimal("42.00")
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "partial",
      "domain_statuses" => { "account_metadata" => "success", "cash" => "failed", "portfolio" => "success", "timeline" => "success" },
      "account" => { "brokerage_account_id" => "DE-MALFORMED", "currency" => "EUR" },
      "positions" => [], "events" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal BigDecimal("42.00"), cash.reload.current_balance
    assert_equal BigDecimal("42.00"), cash.cash_balance
  end

  test "malformed account payload preserves all existing financial data" do
    account = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      trade_republic_account_id: "DE-KEEP",
      currency: "EUR",
      current_balance: BigDecimal("123.45"),
      raw_positions_payload: [ { "isin" => "KEEP", "quantity" => "1", "price" => "123.45" } ],
      raw_timeline_payload: [ { "id" => "keep-event" } ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "partial",
      "domain_statuses" => { "account_metadata" => "failed", "cash" => "success", "portfolio" => "success", "timeline" => "success" },
      "cash" => { "amount" => "0", "currency" => "EUR" },
      "positions" => [], "events" => []
    ))

    assert_raises(Provider::TradeRepublicClient::MalformedResponse) do
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    account.reload
    assert_equal BigDecimal("123.45"), account.current_balance
    assert_equal [ "KEEP" ], account.raw_positions_payload.map { |position| position["isin"] }
    assert_equal [ "keep-event" ], account.raw_timeline_payload.map { |event| event["id"] }
  end

  test "cash timeline retains saveback and round up aggregates while excluding order executions" do
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE-AGG", "currency" => "EUR" },
      "cash" => { "amount" => "10.00", "currency" => "EUR" },
      "positions" => [],
      "events" => [
        { "id" => "trade-1", "eventType" => "TRADING_TRADE_EXECUTED", "category" => "orderExecution" },
        { "id" => "saveback-1", "eventType" => "SAVEBACK_AGGREGATE", "category" => "POC_CREATED" },
        { "id" => "roundup-1", "eventType" => "SPARE_CHANGE_AGGREGATE", "category" => "POC_CREATED" }
      ],
      "newest_event_id" => "roundup-1",
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    portfolio = @item.trade_republic_accounts.find_by!(kind: "portfolio")
    cash = @item.trade_republic_accounts.find_by!(kind: "cash")

    assert_equal %w[trade-1 saveback-1 roundup-1], portfolio.raw_timeline_payload.map { |event| event["id"] }
    assert_equal %w[saveback-1 roundup-1], cash.raw_timeline_payload.map { |event| event["id"] }
    assert cash.raw_timeline_payload.none? { |event| event["category"] == "orderExecution" }
  end

  test "cash timeline cap counts only cash events" do
    events = 3.times.map do |index|
      { "id" => "trade-#{index}", "timestamp" => "2026-09-0#{index + 4}", "category" => "orderExecution" }
    end + 2.times.map do |index|
      { "id" => "card-#{index}", "timestamp" => "2026-09-0#{index + 1}", "category" => "POC_CREATED" }
    end
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE-CAP", "currency" => "EUR" },
      "cash" => { "amount" => "10.00", "currency" => "EUR" },
      "positions" => [],
      "events" => events,
      "newest_event_id" => "trade-2",
      "warnings" => []
    ))

    with_max_timeline_events(2) do
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    cash = @item.trade_republic_accounts.find_by!(kind: "cash")
    assert_equal %w[card-0 card-1], cash.raw_timeline_payload.map { |event| event["id"] }
  end

  test "passes stored exchange symbols so the client can skip instrument lookups" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-KNOWN",
      currency: "EUR",
      raw_positions_payload: [
        { "isin" => "DE000BASF111", "quantity" => "1", "symbol" => "BAS", "exchange_slug" => "XETR" },
        { "isin" => "LU3176111881", "quantity" => "1", "symbol" => "LU3176111881", "exchange_slug" => "TIB" }
      ]
    )
    provider = mock("trade_republic_provider")
    provider.expects(:sync).with(
      has_entries(known_instrument_symbols: { "DE000BASF111" => { "symbol" => "BAS", "exchange_slug" => "XETR" } })
    ).returns(client_result("status" => "session_expired"))

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) do
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end
  end

  test "passes oldest incomplete trade-detail events for targeted enrichment" do
    incomplete_trade = {
      "id" => "trade-old",
      "timestamp" => "2026-05-01T10:00:00Z",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "category" => "orderExecution",
      "detail" => { "amount" => -100.0, "currency" => "EUR" }
    }
    incomplete_savings = {
      "id" => "savings-old",
      "timestamp" => "2026-06-17T10:00:00Z",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "detail" => { "amount" => -25.0, "currency" => "EUR" }
    }
    incomplete_saveback = {
      "id" => "saveback-old",
      "timestamp" => "2026-07-01T10:00:00Z",
      "eventType" => "SAVEBACK_AGGREGATE",
      "category" => "POC_CREATED",
      "detail" => { "amount" => -3.74, "currency" => "EUR" }
    }
    complete = {
      "id" => "savings-done",
      "timestamp" => "2026-08-01T10:00:00Z",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "category" => "orderExecution",
      "detail" => { "amount" => -25.0, "isin" => "IE00B4L5Y983", "quantity" => "0.25", "price" => "100.00", "price_source" => "detail" }
    }
    needs_price = {
      "id" => "trade-needs-price",
      "timestamp" => "2026-08-02T10:00:00Z",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "category" => "orderExecution",
      "detail" => { "amount" => -100.0, "isin" => "US0378331005", "quantity" => "1", "currency" => "EUR" }
    }
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-ENRICH",
      currency: "EUR",
      raw_timeline_payload: [ incomplete_saveback, complete, needs_price, incomplete_savings, incomplete_trade ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).with { |args|
      enrich_ids = Array(args[:enrich_events]).map { |event| event["id"] || event[:id] }
      enrich_ids == %w[trade-old savings-old saveback-old trade-needs-price]
    }.returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE-ENRICH", "currency" => "EUR" },
      "cash" => { "amount" => "1", "currency" => "EUR" },
      "positions" => [],
      "events" => [],
      "newest_event_id" => "trade-needs-price",
      "timeline_pagination_complete" => true,
      "detail_backfill_count" => 0,
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import
  end

  test "a stored transfer without a read note is backfilled into the portfolio and cash payloads" do
    stored = {
      "id" => "transfer-old",
      "timestamp" => "2026-06-17T10:00:00Z",
      "title" => "Max Mustermann",
      "subtitle" => "Completed",
      "eventType" => "INCOMING_TRANSFER",
      "category" => "PAYMENT_RECEIVED",
      "detail" => { "amount" => 50.0, "signed_amount" => 50.0, "currency" => "EUR" }
    }
    read = stored.merge("id" => "transfer-read", "detail" => stored["detail"].merge("note_checked_at" => "2026-06-18T10:00:00Z"))
    @item.trade_republic_accounts.create!(
      kind: "portfolio", name: "Portfolio", trade_republic_account_id: "DE-NOTE", currency: "EUR",
      raw_timeline_payload: [ stored, read ]
    )
    @item.trade_republic_accounts.create!(
      kind: "cash", name: "Cash", trade_republic_account_id: "cash:DE-NOTE", currency: "EUR",
      raw_timeline_payload: [ stored, read ]
    )
    with_note = stored.merge(
      "detail" => stored["detail"].merge("note" => "Invoice 2026-0001", "note_checked_at" => "2026-11-10T10:00:00Z")
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).with { |args|
      Array(args[:enrich_events]).map { |event| event["id"] } == [ "transfer-old" ]
    }.returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE-NOTE", "currency" => "EUR" },
      "cash" => { "amount" => "1", "currency" => "EUR" },
      "positions" => [],
      "events" => [ with_note ],
      "newest_event_id" => "transfer-read",
      "timeline_pagination_complete" => true,
      "detail_backfill_count" => 1,
      "warnings" => []
    ))

    result = TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal 1, result[:detail_backfill_count]
    %w[portfolio cash].each do |kind|
      events = @item.trade_republic_accounts.find_by!(kind: kind).raw_timeline_payload
      assert_equal "Invoice 2026-0001", events.find { |event| event["id"] == "transfer-old" }.dig("detail", "note"), kind
      assert_nil events.find { |event| event["id"] == "transfer-read" }.dig("detail", "note"), kind
    end
  end

  test "a transfer kept only in the cash payload is backfilled and a read one is passed on" do
    transfer = {
      "id" => "transfer-cash-only",
      "timestamp" => "2026-06-17T10:00:00Z",
      "eventType" => "OUTGOING_TRANSFER",
      "category" => "POC_CREATED",
      "detail" => { "amount" => 20.0, "currency" => "EUR" }
    }
    read = transfer.merge("id" => "transfer-read", "detail" => { "amount" => 5.0, "note_checked_at" => "2026-06-18T10:00:00Z" })
    @item.trade_republic_accounts.create!(
      kind: "portfolio", name: "Portfolio", trade_republic_account_id: "DE-CASHONLY", currency: "EUR",
      raw_timeline_payload: [ read ]
    )
    @item.trade_republic_accounts.create!(
      kind: "cash", name: "Cash", trade_republic_account_id: "cash:DE-CASHONLY", currency: "EUR",
      raw_timeline_payload: [ transfer, read ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).with { |args|
      Array(args[:enrich_events]).map { |event| event["id"] } == [ "transfer-cash-only" ] &&
        args[:note_read_event_ids] == [ "transfer-read" ]
    }.returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE-CASHONLY", "currency" => "EUR" },
      "cash" => { "amount" => "1", "currency" => "EUR" },
      "positions" => [],
      "events" => [],
      "newest_event_id" => "transfer-read",
      "timeline_pagination_complete" => true,
      "detail_backfill_count" => 0,
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import
  end

  test "advances newest_event_id when pagination completes with a detail backlog" do
    incomplete = {
      "id" => "savings-old",
      "timestamp" => "2026-06-17T10:00:00Z",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "detail" => { "amount" => -25.0, "currency" => "EUR" }
    }
    @item.update!(newest_event_id: "old-cursor")
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-CURSOR",
      currency: "EUR",
      raw_timeline_payload: [ incomplete ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "partial",
      "domain_statuses" => {
        "account_metadata" => "success",
        "cash" => "success",
        "portfolio" => "success",
        "timeline" => "success",
        "instrument_metadata" => "success"
      },
      "account" => { "brokerage_account_id" => "DE-CURSOR", "currency" => "EUR" },
      "cash" => { "amount" => "1", "currency" => "EUR" },
      "positions" => [],
      "events" => [ incomplete ],
      "newest_event_id" => "new-cursor",
      "timeline_pagination_complete" => true,
      "detail_backfill_count" => 0,
      "warnings" => [ "detail fetch failed for event savings-old" ]
    ))

    result = TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal "new-cursor", @item.reload.newest_event_id
    assert_equal 0, result[:detail_backfill_count]
    assert_equal 1, @item.data_quality_summary[:pending_trade_details]
  end

  test "progressively enrichs incomplete portfolio events across syncs" do
    first = {
      "id" => "savings-1",
      "timestamp" => "2026-01-01T10:00:00Z",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "detail" => { "amount" => -25.0, "currency" => "EUR" }
    }
    second = {
      "id" => "savings-2",
      "timestamp" => "2026-02-01T10:00:00Z",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "detail" => { "amount" => -30.0, "currency" => "EUR" }
    }
    portfolio = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-MULTI",
      currency: "EUR",
      raw_timeline_payload: [ first, second ]
    )

    enriched_first = first.merge(
      "category" => "orderExecution",
      "detail" => first["detail"].merge("isin" => "IE00B4L5Y983", "quantity" => "0.25")
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).twice.returns(
      client_result(
        "status" => "ok",
        "session_txt" => "# refreshed cookies",
        "account" => { "brokerage_account_id" => "DE-MULTI", "currency" => "EUR" },
        "cash" => { "amount" => "1", "currency" => "EUR" },
        "positions" => [],
        "events" => [ enriched_first ],
        "newest_event_id" => "cursor-1",
        "timeline_pagination_complete" => true,
        "detail_backfill_count" => 1,
        "warnings" => []
      ),
      client_result(
        "status" => "ok",
        "session_txt" => "# refreshed cookies",
        "account" => { "brokerage_account_id" => "DE-MULTI", "currency" => "EUR" },
        "cash" => { "amount" => "1", "currency" => "EUR" },
        "positions" => [],
        "events" => [ second.merge(
          "category" => "orderExecution",
          "detail" => second["detail"].merge("isin" => "US0378331005", "quantity" => "0.10")
        ) ],
        "newest_event_id" => "cursor-1",
        "timeline_pagination_complete" => true,
        "detail_backfill_count" => 1,
        "warnings" => []
      )
    )

    first_result = TradeRepublicItem::Importer.new(@item, provider: provider).import
    assert_equal 1, first_result[:detail_backfill_count]
    stored_after_first = portfolio.reload.raw_timeline_payload.index_by { |event| event["id"] }
    assert_equal "IE00B4L5Y983", stored_after_first["savings-1"].dig("detail", "isin")
    assert_nil stored_after_first["savings-2"].dig("detail", "isin")
    assert_equal 1, @item.data_quality_summary[:pending_trade_details]

    second_result = TradeRepublicItem::Importer.new(@item, provider: provider).import
    assert_equal 1, second_result[:detail_backfill_count]
    stored_after_second = portfolio.reload.raw_timeline_payload.index_by { |event| event["id"] }
    assert_equal "IE00B4L5Y983", stored_after_second["savings-1"].dig("detail", "isin")
    assert_equal "0.25", stored_after_second["savings-1"].dig("detail", "quantity")
    assert_equal "US0378331005", stored_after_second["savings-2"].dig("detail", "isin")
    assert_equal 0, @item.data_quality_summary[:pending_trade_details]
  end

  test "backfills an amount-only savings-plan event and removes the stale cash copy" do
    incomplete = {
      "id" => "savings-1",
      "timestamp" => "2026-06-17T10:00:00Z",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "detail" => { "amount" => -25.0, "currency" => "EUR" }
    }
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-BACKFILL",
      currency: "EUR",
      raw_timeline_payload: [ incomplete ]
    )
    cash = @item.trade_republic_accounts.create!(
      kind: "cash",
      name: "Cash",
      trade_republic_account_id: "cash:DE-BACKFILL",
      currency: "EUR",
      raw_timeline_payload: [ incomplete ]
    )

    enriched = incomplete.merge(
      "category" => "orderExecution",
      "detail" => {
        "amount" => -25.0,
        "currency" => "EUR",
        "isin" => "IE00B4L5Y983",
        "quantity" => "0.25",
        "name" => "MSCI World"
      }
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE-BACKFILL", "currency" => "EUR" },
      "cash" => { "amount" => "10.00", "currency" => "EUR" },
      "positions" => [],
      "events" => [ enriched ],
      "newest_event_id" => "savings-1",
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    portfolio = @item.trade_republic_accounts.find_by!(kind: "portfolio")
    stored = portfolio.reload.raw_timeline_payload.find { |event| event["id"] == "savings-1" }

    assert_equal "orderExecution", stored["category"]
    assert_equal "IE00B4L5Y983", stored.dig("detail", "isin")
    assert_equal "0.25", stored.dig("detail", "quantity")
    assert cash.reload.raw_timeline_payload.none? { |event| event["id"] == "savings-1" }
  end

  test "preserves enriched savings-plan details when a thin timeline copy reappears" do
    rich = {
      "id" => "savings-1",
      "timestamp" => "2026-06-17T10:00:00Z",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "category" => "orderExecution",
      "detail" => {
        "amount" => -25.0,
        "currency" => "EUR",
        "isin" => "IE00B4L5Y983",
        "quantity" => "0.25"
      }
    }
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-RICH",
      currency: "EUR",
      raw_timeline_payload: [ rich ]
    )

    thin = {
      "id" => "savings-1",
      "timestamp" => "2026-06-17T10:00:00Z",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "category" => "orderExecution",
      "detail" => { "amount" => -25.0, "currency" => "EUR" }
    }

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(
      "status" => "ok",
      "session_txt" => "# refreshed cookies",
      "account" => { "brokerage_account_id" => "DE-RICH", "currency" => "EUR" },
      "cash" => { "amount" => "1", "currency" => "EUR" },
      "positions" => [],
      "events" => [ thin ],
      "newest_event_id" => "savings-1",
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    stored = @item.trade_republic_accounts.find_by!(kind: "portfolio").reload.raw_timeline_payload.first
    assert_equal "IE00B4L5Y983", stored.dig("detail", "isin")
    assert_equal "0.25", stored.dig("detail", "quantity")
    assert_equal "EUR", stored.dig("detail", "currency")
  end

  test "prefer_richer_timeline_event merges newer lifecycle fields including false flags" do
    importer = TradeRepublicItem::Importer.new(@item, provider: mock("provider"))
    previous = {
      id: "card-1",
      category: "POC_CREATED",
      status: "AUTHORIZED",
      deleted: true,
      hidden: true,
      detail: { amount: -10.0, isin: "US0378331005" }
    }
    incoming = {
      id: "card-1",
      category: "POC_CREATED",
      status: "EXECUTED",
      deleted: false,
      hidden: false,
      detail: { amount: -10.0, currency: "EUR" }
    }

    merged = importer.send(:prefer_richer_timeline_event, previous, incoming)

    assert_equal "EXECUTED", merged[:status]
    assert_equal false, merged[:deleted]
    assert_equal false, merged[:hidden]
    assert_equal "US0378331005", merged.dig(:detail, :isin)
    assert_equal "EUR", merged.dig(:detail, :currency)
  end

  test "events needing detail enrichment exclude non-importable lifecycle events" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-ENRICH",
      currency: "EUR",
      raw_timeline_payload: [
        {
          "id" => "declined-savings",
          "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
          "category" => "orderExecution",
          "status" => "DECLINED",
          "detail" => { "amount" => -25.0 }
        },
        {
          "id" => "admin-verify",
          "eventType" => "CARD_VERIFICATION"
        },
        {
          "id" => "incomplete-ok",
          "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
          "category" => "orderExecution",
          "status" => "EXECUTED",
          "detail" => { "amount" => -25.0 }
        }
      ]
    )

    enrich_ids = TradeRepublicItem::Importer.new(@item, provider: mock("provider"))
      .send(:events_needing_detail_enrichment)
      .map { |event| event["id"] || event[:id] }

    assert_equal [ "incomplete-ok" ], enrich_ids
  end

  test "detail enrichment tries never-attempted events first, then the least recently attempted" do
    attempted_key = Provider::TradeRepublicClient::DETAIL_BACKFILL_ATTEMPTED_AT_KEY
    incomplete = ->(id, timestamp, attempted_at = nil) {
      {
        "id" => id,
        "timestamp" => timestamp,
        "eventType" => "TRADING_TRADE_EXECUTED",
        "category" => "orderExecution",
        "detail" => { "amount" => -100.0, attempted_key => attempted_at }.compact
      }
    }
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-ROTATE",
      currency: "EUR",
      raw_timeline_payload: [
        incomplete.call("old-recent-attempt", "2024-01-01T10:00:00Z", 1.hour.ago.iso8601),
        incomplete.call("old-early-attempt", "2024-02-01T10:00:00Z", 2.days.ago.iso8601),
        incomplete.call("new-never-attempted", "2025-11-18T11:19:31Z"),
        {
          "id" => "needs-price",
          "timestamp" => 1.day.ago.iso8601,
          "eventType" => "TRADING_TRADE_EXECUTED",
          "category" => "orderExecution",
          "detail" => { "isin" => "US0378331005", "quantity" => "1", "amount" => -100.0 }
        }
      ]
    )

    enrich_ids = TradeRepublicItem::Importer.new(@item, provider: mock("provider"))
      .send(:events_needing_detail_enrichment)
      .map { |event| event["id"] }

    assert_equal %w[new-never-attempted needs-price old-early-attempt old-recent-attempt], enrich_ids
  end

  test "events needing detail enrichment include complete trades without a price read from the detail" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-PRICE",
      currency: "EUR",
      raw_timeline_payload: [
        {
          "id" => "needs-price",
          "timestamp" => "2024-03-28T10:00:00Z",
          "eventType" => "TRADING_TRADE_EXECUTED",
          "category" => "orderExecution",
          "detail" => {
            "isin" => "IE00B5BMR087",
            "quantity" => "2",
            "amount" => "1024.92",
            "currency" => "EUR"
          }
        },
        {
          "id" => "has-price",
          "timestamp" => "2024-03-29T10:00:00Z",
          "eventType" => "TRADING_TRADE_EXECUTED",
          "category" => "orderExecution",
          "detail" => {
            "isin" => "IE00B5BMR087",
            "quantity" => "1",
            "amount" => "500.00",
            "price" => "500.00",
            "price_source" => "detail",
            "currency" => "EUR"
          }
        },
        {
          "id" => "derived-price",
          "timestamp" => "2024-03-30T10:00:00Z",
          "eventType" => "TRADING_TRADE_EXECUTED",
          "category" => "orderExecution",
          "detail" => {
            "isin" => "IE00B5BMR087",
            "quantity" => "0.055",
            "amount" => "10.04",
            "price" => "182.54545454545454545454545454545",
            "currency" => "EUR"
          }
        }
      ]
    )

    enrich_ids = TradeRepublicItem::Importer.new(@item, provider: mock("provider"))
      .send(:events_needing_detail_enrichment)
      .map { |event| event["id"] || event[:id] }

    assert_equal [ "needs-price", "derived-price" ], enrich_ids
  end

  test "apply_instrument_symbols stamps merged timeline events that lacked a ticker" do
    importer = TradeRepublicItem::Importer.new(@item, provider: mock("provider"))
    events = [
      {
        id: "old-sell",
        category: "orderExecution",
        detail: { isin: "NL0000303709", quantity: "-5", amount: "80.00" }
      }.with_indifferent_access,
      {
        id: "already-resolved",
        category: "orderExecution",
        detail: { isin: "DE000BASF111", symbol: "BAS", exchange_slug: "XETR", quantity: "1" }
      }.with_indifferent_access
    ]

    importer.send(:apply_instrument_symbols!, events, {
      "NL0000303709" => { "symbol" => "ABN", "exchange_slug" => "XETR" },
      "DE000BASF111" => { "symbol" => "SHOULD_NOT_OVERRIDE", "exchange_slug" => "XETR" }
    })

    assert_equal "ABN", events.first.dig(:detail, :symbol)
    assert_equal "XETR", events.first.dig(:detail, :exchange_slug)
    assert_equal "BAS", events.last.dig(:detail, :symbol)
  end

  test "import applies instrument_symbols to previously stored trades without symbols" do
    portfolio = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-SYMBOLS",
      currency: "EUR",
      raw_timeline_payload: [
        {
          "id" => "historical-sell",
          "timestamp" => "2025-01-01T10:00:00Z",
          "category" => "orderExecution",
          "eventType" => "TRADING_TRADE_EXECUTED",
          "detail" => {
            "isin" => "NL0000303709",
            "quantity" => "-10",
            "amount" => "150.00",
            "currency" => "EUR"
          }
        }
      ]
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).with(
      has_entries(symbol_lookup_isins: [ "NL0000303709" ])
    ).returns(client_result(
      "status" => "ok",
      "session_txt" => "# cookies",
      "account" => { "brokerage_account_id" => "DE-SYMBOLS", "currency" => "EUR" },
      "cash" => { "amount" => "100.00", "currency" => "EUR" },
      "positions" => [],
      "events" => [],
      "instrument_symbols" => {
        "NL0000303709" => { "symbol" => "ABN", "exchange_slug" => "XETR" }
      },
      "newest_event_id" => "historical-sell",
      "timeline_pagination_complete" => true,
      "warnings" => []
    ))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    stored = portfolio.reload.raw_timeline_payload.first
    assert_equal "ABN", stored.dig("detail", "symbol") || stored.dig("detail", :symbol)
    assert_equal "XETR", stored.dig("detail", "exchange_slug") || stored.dig("detail", :exchange_slug)
  end

  test "unresolved symbol lookups are stamped and not retried within a day" do
    portfolio = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-UNRESOLVED",
      currency: "EUR",
      raw_timeline_payload: [
        {
          "id" => "historical-sell",
          "timestamp" => "2025-01-01T10:00:00Z",
          "category" => "orderExecution",
          "eventType" => "TRADING_TRADE_EXECUTED",
          "detail" => { "isin" => "CA60255C8850", "quantity" => "-10", "amount" => "150.00", "currency" => "EUR" }
        }
      ]
    )
    sync_result = client_result(
      "status" => "ok",
      "session_txt" => "# cookies",
      "account" => { "brokerage_account_id" => "DE-UNRESOLVED", "currency" => "EUR" },
      "cash" => { "amount" => "100.00", "currency" => "EUR" },
      "positions" => [],
      "events" => [],
      "instrument_symbols" => {},
      "unresolved_symbol_isins" => [ "CA60255C8850" ],
      "newest_event_id" => "historical-sell",
      "timeline_pagination_complete" => true,
      "warnings" => []
    )
    provider = mock("trade_republic_provider")
    provider.expects(:sync).with(has_entries(symbol_lookup_isins: [ "CA60255C8850" ])).returns(sync_result)
    provider.expects(:sync).with(has_entries(symbol_lookup_isins: [])).returns(sync_result)

    TradeRepublicItem::Importer.new(@item, provider: provider).import
    detail = portfolio.reload.raw_timeline_payload.first["detail"]
    first_attempt = detail[Provider::TradeRepublicClient::SYMBOL_LOOKUP_FIRST_ATTEMPTED_AT_KEY]
    assert first_attempt.present?
    assert detail[Provider::TradeRepublicClient::SYMBOL_LOOKUP_ATTEMPTED_AT_KEY].present?

    travel 1.hour do
      TradeRepublicItem::Importer.new(@item.reload, provider: provider).import
    end
    assert_equal first_attempt,
      portfolio.reload.raw_timeline_payload.first.dig("detail", Provider::TradeRepublicClient::SYMBOL_LOOKUP_FIRST_ATTEMPTED_AT_KEY)
  end

  test "isins_needing_symbol_lookup skips trades that already have a ticker and bonds" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-LOOKUP",
      currency: "EUR",
      raw_timeline_payload: [
        {
          "id" => "need-lookup",
          "category" => "orderExecution",
          "eventType" => "TRADING_TRADE_EXECUTED",
          "detail" => { "isin" => "NL0000303709", "quantity" => "-1", "amount" => "10" }
        },
        {
          "id" => "already-have",
          "category" => "orderExecution",
          "eventType" => "TRADING_TRADE_EXECUTED",
          "detail" => {
            "isin" => "DE000BASF111",
            "symbol" => "BAS",
            "exchange_slug" => "XETR",
            "quantity" => "1",
            "amount" => "10"
          }
        },
        {
          "id" => "bond",
          "category" => "orderExecution",
          "eventType" => "TRADING_TRADE_EXECUTED",
          "detail" => { "isin" => "IT0005377152", "quantity" => "2677.95", "amount" => "2498.31", "instrument_type" => "bond" }
        }
      ]
    )

    isins = TradeRepublicItem::Importer.new(@item, provider: mock("provider"))
      .send(:isins_needing_symbol_lookup)

    assert_equal [ "NL0000303709" ], isins
  end

  test "import creates a PEA account with its positions, cash and timeline events" do
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(pea_sync_data))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    pea = @item.trade_republic_accounts.find_by(kind: "pea")
    assert_equal "pea:PEA-SEC", pea.trade_republic_account_id
    assert_equal "Trade Republic PEA (PEA-SEC)", pea.name
    assert_equal BigDecimal("40"), pea.cash_balance
    assert_equal BigDecimal("340"), pea.current_balance
    assert_equal [ "FR0011550185" ], pea.raw_positions_payload.map { |position| position["isin"] }
    assert pea.holdings_snapshot_complete?
    assert_equal "PEA-CASH", pea.provider_cash_account_id
    assert_not_nil pea.timeline_backfilled_at
    assert_equal %w[evt_pea_buy evt_pea_transfer], pea.raw_timeline_payload.map { |event| event["id"] }.sort

    portfolio = @item.trade_republic_accounts.find_by(kind: "portfolio")
    assert_equal %w[evt_cto_buy evt_pea_transfer], portfolio.raw_timeline_payload.map { |event| event["id"] }.sort
    assert_equal BigDecimal("200"), portfolio.current_balance
    cash = @item.trade_republic_accounts.find_by(kind: "cash")
    assert_equal [ "evt_pea_transfer" ], cash.raw_timeline_payload.map { |event| event["id"] }
  end

  test "first PEA sync refetches the whole timeline to move stored PEA trades" do
    portfolio = @item.trade_republic_accounts.create!(
      kind: "portfolio",
      trade_republic_account_id: "CTO-SEC",
      name: "Trade Republic Portfolio",
      currency: "EUR",
      raw_timeline_payload: [
        { "id" => "evt_pea_buy", "timestamp" => "2026-11-01T10:00:00Z", "category" => "orderExecution", "eventType" => "TRADING_TRADE_EXECUTED" },
        { "id" => "evt_cto_buy", "timestamp" => "2026-11-02T10:00:00Z", "category" => "orderExecution", "eventType" => "TRADING_TRADE_EXECUTED" }
      ]
    )
    @item.update!(newest_event_id: "evt_cto_buy")

    provider = mock("trade_republic_provider")
    sequence = sequence("pea_first_sync")
    provider.expects(:sync).with { |args| args[:known_newest_event_id] == "evt_cto_buy" }
      .in_sequence(sequence).returns(client_result(pea_sync_data("events" => [])))
    provider.expects(:sync).with { |args| args[:known_newest_event_id].nil? && args[:timeline_cursors] == {} }
      .in_sequence(sequence).returns(client_result(pea_sync_data))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal %w[evt_cto_buy evt_pea_transfer], portfolio.reload.raw_timeline_payload.map { |event| event["id"] }.sort
    pea = @item.trade_republic_accounts.find_by(kind: "pea")
    assert_includes pea.raw_timeline_payload.map { |event| event["id"] }, "evt_pea_buy"
    assert_not_nil pea.timeline_backfilled_at
  end

  test "PEA backfill is retried until a whole timeline fetch completes" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio", trade_republic_account_id: "CTO-SEC", name: "Portfolio", currency: "EUR",
      raw_timeline_payload: [ { "id" => "evt_old", "timestamp" => "2026-10-01T10:00:00Z", "category" => "orderExecution" } ]
    )
    pea = @item.trade_republic_accounts.create!(
      kind: "pea", trade_republic_account_id: "pea:PEA-SEC", name: "PEA", currency: "EUR", provider_cash_account_id: "PEA-CASH"
    )
    @item.update!(newest_event_id: "evt_old")

    provider = mock("trade_republic_provider")
    incomplete = sequence("incomplete_backfill")
    provider.expects(:sync).with { |args| args[:known_newest_event_id] == "evt_old" }
      .in_sequence(incomplete).returns(client_result(pea_sync_data("events" => [])))
    provider.expects(:sync).with { |args| args[:known_newest_event_id].nil? }
      .in_sequence(incomplete).returns(client_result(pea_sync_data("timeline_pagination_complete" => false)))
    TradeRepublicItem::Importer.new(@item, provider: provider).import
    assert_nil pea.reload.timeline_backfilled_at

    provider = mock("trade_republic_provider")
    complete = sequence("complete_backfill")
    provider.expects(:sync).with { |args| args[:known_newest_event_id].present? }
      .in_sequence(complete).returns(client_result(pea_sync_data("events" => [])))
    provider.expects(:sync).with { |args| args[:known_newest_event_id].nil? }
      .in_sequence(complete).returns(client_result(pea_sync_data))
    TradeRepublicItem::Importer.new(@item.reload, provider: provider).import
    assert_not_nil pea.reload.timeline_backfilled_at
  end

  test "PEA backfill follows the history cursors instead of restarting" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio", trade_republic_account_id: "CTO-SEC", name: "Portfolio", currency: "EUR",
      raw_timeline_payload: [ { "id" => "evt_old", "timestamp" => "2026-10-01T10:00:00Z", "category" => "orderExecution" } ]
    )
    @item.update!(newest_event_id: "evt_old")
    pending_history = { "timelineTransactions" => { "newest_event_id" => "evt_cto_buy", "backfill_cursor" => "older-page" } }

    provider = mock("trade_republic_provider")
    first = sequence("backfill_start")
    provider.expects(:sync).with { |args| args[:known_newest_event_id] == "evt_old" }
      .in_sequence(first).returns(client_result(pea_sync_data("events" => [])))
    provider.expects(:sync).with { |args| args[:known_newest_event_id].nil? }
      .in_sequence(first).returns(client_result(pea_sync_data("timeline_cursors" => pending_history)))
    TradeRepublicItem::Importer.new(@item, provider: provider).import

    pea = @item.trade_republic_accounts.find_by(kind: "pea")
    assert_not_nil pea.timeline_backfill_started_at
    assert_nil pea.timeline_backfilled_at

    # History pages remain: the next sync continues them, no new full fetch.
    provider = mock("trade_republic_provider")
    provider.expects(:sync).once.with { |args| args[:known_newest_event_id].present? && args[:timeline_cursors] == pending_history }
      .returns(client_result(pea_sync_data("events" => [], "timeline_cursors" => { "timelineTransactions" => { "newest_event_id" => "evt_cto_buy" } })))
    TradeRepublicItem::Importer.new(@item.reload, provider: provider).import

    assert_not_nil pea.reload.timeline_backfilled_at
  end

  test "an empty primary timeline does not restart a running PEA backfill" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio", trade_republic_account_id: "CTO-SEC", name: "Portfolio", currency: "EUR", raw_timeline_payload: []
    )
    @item.trade_republic_accounts.create!(
      kind: "pea", trade_republic_account_id: "pea:PEA-SEC", name: "PEA", currency: "EUR",
      provider_cash_account_id: "PEA-CASH", timeline_backfill_started_at: 1.hour.ago,
      raw_timeline_payload: [ { "id" => "evt_pea_old", "timestamp" => "2026-10-01T10:00:00Z", "category" => "orderExecution", "cashAccountNumber" => "PEA-CASH" } ]
    )
    pending_history = { "timelineTransactions" => { "newest_event_id" => "evt_pea_old", "backfill_cursor" => "older-page" } }
    @item.update!(newest_event_id: "evt_pea_old", timeline_cursors: pending_history)

    provider = mock("trade_republic_provider")
    provider.expects(:sync).once
      .with { |args| args[:known_newest_event_id] == "evt_pea_old" && args[:timeline_cursors] == pending_history }
      .returns(client_result(pea_sync_data("events" => [], "timeline_cursors" => pending_history)))

    pea = @item.trade_republic_accounts.find_by(kind: "pea")
    started_at = pea.timeline_backfill_started_at

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal pending_history, @item.reload.timeline_cursors
    pea.reload
    assert_equal started_at.to_i, pea.timeline_backfill_started_at.to_i
    assert_nil pea.timeline_backfilled_at
    assert_includes pea.raw_timeline_payload.map { |event| event["id"] }, "evt_pea_old"
  end

  test "an empty primary timeline next to PEA events does not force a full fetch" do
    @item.trade_republic_accounts.create!(
      kind: "portfolio", trade_republic_account_id: "CTO-SEC", name: "Portfolio", currency: "EUR", raw_timeline_payload: []
    )
    @item.trade_republic_accounts.create!(
      kind: "pea", trade_republic_account_id: "pea:PEA-SEC", name: "PEA", currency: "EUR", provider_cash_account_id: "PEA-CASH",
      timeline_backfill_started_at: 2.days.ago, timeline_backfilled_at: 1.day.ago,
      raw_timeline_payload: [ { "id" => "evt_pea_old", "timestamp" => "2026-10-01T10:00:00Z", "category" => "orderExecution", "cashAccountNumber" => "PEA-CASH" } ]
    )
    @item.update!(newest_event_id: "evt_pea_old")

    provider = mock("trade_republic_provider")
    provider.expects(:sync).once.with { |args| args[:known_newest_event_id] == "evt_pea_old" }
      .returns(client_result(pea_sync_data("events" => [])))

    TradeRepublicItem::Importer.new(@item, provider: provider).import
  end

  test "events of a second tax wrapper stay on the primary account" do
    second = pea_sync_data["tax_wrapper_accounts"].first.merge("securities_account_id" => "PEA2-SEC", "cash_account_id" => "PEA2-CASH")
    events = pea_sync_data["events"] + [
      { "id" => "evt_pea2_buy", "timestamp" => "2026-11-01T11:00:00Z", "category" => "orderExecution", "eventType" => "TRADING_TRADE_EXECUTED", "cashAccountNumber" => "PEA2-CASH" }
    ]
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(pea_sync_data(
      "tax_wrapper_accounts" => pea_sync_data["tax_wrapper_accounts"] + [ second ],
      "events" => events
    )))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    portfolio = @item.trade_republic_accounts.find_by(kind: "portfolio")
    assert_includes portfolio.raw_timeline_payload.map { |event| event["id"] }, "evt_pea2_buy"
    pea = @item.trade_republic_accounts.find_by(kind: "pea")
    assert_not_includes pea.raw_timeline_payload.map { |event| event["id"] }, "evt_pea2_buy"
  end

  test "first PEA balance uses the known positions when its cash fails" do
    wrapper = pea_sync_data["tax_wrapper_accounts"].first.except("cash").merge(
      "domain_statuses" => { "cash" => "failed", "portfolio" => "success" }
    )
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(pea_sync_data("tax_wrapper_accounts" => [ wrapper ])))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal BigDecimal("300"), @item.trade_republic_accounts.find_by(kind: "pea").current_balance
  end

  test "first PEA balance uses the known cash when its positions fail" do
    wrapper = pea_sync_data["tax_wrapper_accounts"].first.merge(
      "positions" => [],
      "domain_statuses" => { "cash" => "success", "portfolio" => "failed" }
    )
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(client_result(pea_sync_data("tax_wrapper_accounts" => [ wrapper ])))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    pea = @item.trade_republic_accounts.find_by(kind: "pea")
    assert_equal BigDecimal("40"), pea.current_balance
    assert_equal BigDecimal("40"), pea.cash_balance
  end

  test "known PEA does not trigger a full timeline refetch" do
    @item.trade_republic_accounts.create!(
      kind: "pea", trade_republic_account_id: "pea:PEA-SEC", name: "PEA", currency: "EUR",
      timeline_backfill_started_at: 2.days.ago, timeline_backfilled_at: 1.day.ago
    )
    @item.update!(newest_event_id: "evt_old")

    provider = mock("trade_republic_provider")
    provider.expects(:sync).once.with { |args| args[:known_newest_event_id] == "evt_old" }
      .returns(client_result(pea_sync_data))

    TradeRepublicItem::Importer.new(@item, provider: provider).import
  end

  test "PEA keeps its snapshot and still takes its events when the account pairs fail" do
    pea = @item.trade_republic_accounts.create!(
      kind: "pea",
      trade_republic_account_id: "pea:PEA-SEC",
      name: "PEA",
      currency: "EUR",
      provider_cash_account_id: "PEA-CASH",
      timeline_backfilled_at: 1.day.ago,
      cash_balance: BigDecimal("40"),
      current_balance: BigDecimal("340"),
      raw_positions_payload: [ { "isin" => "FR0011550185", "quantity" => "10", "price" => "30" } ],
      raw_timeline_payload: [
        { "id" => "evt_pea_old", "timestamp" => "2026-10-01T10:00:00Z", "category" => "orderExecution", "eventType" => "TRADING_TRADE_EXECUTED", "cashAccountNumber" => "PEA-CASH" }
      ]
    )

    provider = mock("trade_republic_provider")
    data = pea_sync_data("tax_wrapper_accounts" => [])
    data["account"] = data["account"].merge("currency" => "USD")
    provider.expects(:sync).returns(client_result(data))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    pea.reload
    assert_equal "EUR", pea.currency
    assert_equal BigDecimal("40"), pea.cash_balance
    assert_equal BigDecimal("340"), pea.current_balance
    assert_equal 1, pea.raw_positions_payload.size
    assert_equal %w[evt_pea_buy evt_pea_old evt_pea_transfer], pea.raw_timeline_payload.map { |event| event["id"] }.sort
    portfolio = @item.trade_republic_accounts.find_by(kind: "portfolio")
    assert_not_includes portfolio.raw_timeline_payload.map { |event| event["id"] }, "evt_pea_buy"
  end

  private

    def pea_sync_data(overrides = {})
      {
        "status" => "ok",
        "account" => { "brokerage_account_id" => "CTO-SEC", "currency" => "EUR", "cash_account_id" => "CTO-CASH" },
        "cash" => { "amount" => "100", "currency" => "EUR" },
        "positions" => [ { "isin" => "US0378331005", "name" => "Apple Inc.", "quantity" => "2", "price" => "100" } ],
        "tax_wrapper_accounts" => [
          {
            "product_type" => "TAX_WRAPPER",
            "securities_account_id" => "PEA-SEC",
            "cash_account_id" => "PEA-CASH",
            "currency" => "EUR",
            "cash" => { "amount" => "40", "currency" => "EUR" },
            "positions" => [ { "isin" => "FR0011550185", "name" => "ETF", "quantity" => "10", "price" => "30" } ],
            "position_warnings" => [],
            "domain_statuses" => { "cash" => "success", "portfolio" => "success" }
          }
        ],
        "events" => [
          { "id" => "evt_cto_buy", "timestamp" => "2026-11-02T10:00:00Z", "category" => "orderExecution", "eventType" => "TRADING_TRADE_EXECUTED", "cashAccountNumber" => "CTO-CASH" },
          { "id" => "evt_pea_buy", "timestamp" => "2026-11-01T10:00:00Z", "category" => "orderExecution", "eventType" => "TRADING_TRADE_EXECUTED", "cashAccountNumber" => "PEA-CASH" },
          { "id" => "evt_pea_transfer", "timestamp" => "2026-11-01T09:00:00Z", "eventType" => "PEA_DEPOSIT_DEBIT", "cashAccountNumber" => "CTO-CASH", "detail" => { "amount" => "300", "currency" => "EUR" } }
        ],
        "newest_event_id" => "evt_cto_buy",
        "timeline_pagination_complete" => true,
        "warnings" => []
      }.merge(overrides)
    end

    def ok_sync(overrides = {})
      {
        "status" => "ok",
        "account" => { "brokerage_account_id" => "DE9998", "currency" => "EUR" },
        "cash" => { "amount" => "1", "currency" => "EUR" },
        "positions" => [],
        "events" => [],
        "warnings" => []
      }.merge(overrides)
    end

    def client_result(data)
      Provider::TradeRepublicClient::Result.new(data: data)
    end

    def timeline_cursor_result(timeline_cursors, overrides = {})
      client_result({
        "status" => "ok",
        "account" => { "brokerage_account_id" => "DE-CURSOR", "currency" => "EUR" },
        "cash" => { "amount" => "1", "currency" => "EUR" },
        "positions" => [],
        "events" => [],
        "newest_event_id" => nil,
        "timeline_pagination_complete" => true,
        "timeline_cursors" => timeline_cursors,
        "warnings" => []
      }.merge(overrides))
    end

    def with_max_timeline_events(limit)
      original = TradeRepublicItem::Importer::MAX_TIMELINE_EVENTS
      TradeRepublicItem::Importer.send(:remove_const, :MAX_TIMELINE_EVENTS)
      TradeRepublicItem::Importer.const_set(:MAX_TIMELINE_EVENTS, limit)
      yield
    ensure
      TradeRepublicItem::Importer.send(:remove_const, :MAX_TIMELINE_EVENTS)
      TradeRepublicItem::Importer.const_set(:MAX_TIMELINE_EVENTS, original)
    end
end
