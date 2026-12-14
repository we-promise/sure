require "test_helper"

class TradeRepublicClientTest < ActiveSupport::TestCase
  setup do
    @client = Provider::TradeRepublicClient.new(phone_number: "+491701234567", pin: "1234")
  end

  test "authentication requires a transient PIN" do
    client = Provider::TradeRepublicClient.new(phone_number: "+491701234567")

    assert_raises(Provider::TradeRepublicClient::ConfigurationError) do
      client.initiate_login
    end
  end

  test "sync requires an encrypted session blob" do
    assert_raises(Provider::TradeRepublicClient::ConfigurationError) do
      @client.sync(session_txt: nil)
    end
  end

  test "authenticated login rejects an account without a securities account number" do
    response_class = Struct.new(:code, :body) do
      def is_a?(klass)
        return true if klass == Net::HTTPSuccess

        super
      end
    end
    session = mock
    session.stubs(:login_headers).returns({})
    session.expects(:get).with("/api/v2/auth/account", headers: {}).returns(
      response_class.new("200", { "currency" => "EUR" }.to_json)
    )

    error = assert_raises(Provider::TradeRepublicClient::MalformedResponse) do
      @client.send(:authenticated_session_result, session)
    end

    assert_match(/securities account number/i, error.message)
  end

  test "reconstructs Trade Republic delta websocket payloads" do
    previous = '{"items":[1,2,3]}'
    delta = "=15\t+%2C4%5D%7D"

    assert_equal '{"items":[1,2,3,4]}', @client.send(:apply_delta, previous, delta)
  end

  test "rejects a delta without a base response" do
    assert_raises(Provider::TradeRepublicClient::MalformedResponse) do
      @client.send(:apply_delta, nil, "=2")
    end
  end

  test "extracts provider error codes from both supported response shapes" do
    response = Struct.new(:body)
    top_level = response.new('{"errorCode":"MISSING_REQUIRED_HEADER"}')
    nested = response.new('{"errors":[{"errorCode":"AUTHENTICATION_ERROR"}]}')

    assert_equal "MISSING_REQUIRED_HEADER", @client.send(:response_error_code, top_level)
    assert_equal "AUTHENTICATION_ERROR", @client.send(:response_error_code, nested)
  end

  test "surfaces WAF failures as an actionable provider error" do
    response = Struct.new(:body, :code).new('{"errorCode":"MISSING_REQUIRED_HEADER"}', "400")

    assert_raises(Provider::TradeRepublicClient::WafRequired) do
      @client.send(:raise_http_error, response)
    end
  end

  test "normalizes current timeline event types to import categories" do
    assert_equal "orderExecution", Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["TRADING_TRADE_EXECUTED"]
    assert_equal "orderExecution", Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["TRADE_INVOICE"]
    assert_equal "orderExecution", Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["SAVINGS_PLAN_INVOICE_CREATED"]
    assert_equal "DIVIDEND", Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["DIVIDEND"]
    assert_equal "orderExecution", Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["PRIVATE_MARKET_FUND_TRADE_EXECUTED"]
    assert_equal "POC_CREATED", Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["CARD_ATM_WITHDRAWAL"]
    assert_equal "POC_CREATED", Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["CARD_TRANSACTION"]
    assert_equal "POC_CREATED", Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["CARD_CASH_BACK"]
    assert_nil Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["TRADING_SAVINGSPLAN_EXECUTION_FAILED"]
  end

  test "merges transaction and activity timelines without duplicate events" do
    responses = {
      "timelineTransactions" => timeline_pass([ { "id" => "cash-1", "timestamp" => "2026-08-02" } ], "cash-1"),
      "timelineActivityLog" => timeline_pass([ { "id" => "cash-1", "timestamp" => "2026-08-02" }, { "id" => "trade-1", "timestamp" => "2026-08-03" } ], "trade-1")
    }
    @client.define_singleton_method(:collect_timeline_topic) do |_websocket, topic:, **_|
      responses.fetch(topic)
    end

    timeline = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: nil, max_pages: 2)

    assert_equal %w[cash-1 trade-1], timeline.events.map { |event| event["id"] }
    assert_equal "trade-1", timeline.newest_event_id
    assert_empty timeline.warnings
    assert_equal(
      { "timelineTransactions" => { "newest_event_id" => "cash-1" }, "timelineActivityLog" => { "newest_event_id" => "trade-1" } },
      timeline.cursors
    )
  end

  test "advances the list cursor when only trade details remain pending" do
    responses = {
      "timelineTransactions" => timeline_pass([ {
        "id" => "trade-1",
        "timestamp" => "2026-08-02",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "category" => "orderExecution",
        "detail" => { "amount" => -100.0 }
      } ], "trade-1"),
      "timelineActivityLog" => timeline_pass([], nil)
    }
    @client.define_singleton_method(:collect_timeline_topic) do |_websocket, topic:, **_|
      responses.fetch(topic)
    end
    @client.define_singleton_method(:subscribe) do |_websocket, **_|
      raise Provider::TradeRepublicClient::MalformedResponse, "no budget"
    end

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 2,
      enrich_events: []
    )

    assert_equal [ "trade-1" ], timeline.events.map { |event| event["id"] }
    assert_equal "trade-1", timeline.newest_event_id
    assert timeline.pagination_complete
    assert_equal 0, timeline.detail_backfill_count
    assert_includes timeline.warnings, "detail fetch failed for event trade-1"
  end

  test "hands a truncated first sync over to the history backfill" do
    stub_timeline_pages(
      nil => [ "tx-1", "2026-08-04", "page-2" ],
      "page-2" => [ "tx-2", "2026-08-03", "page-3" ],
      "page-3" => [ "tx-3", "2026-08-02", "page-4" ],
      "page-4" => [ "tx-4", "2026-08-01", "page-5" ]
    )

    timeline = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: nil, max_pages: 2)

    assert_equal %w[tx-1 tx-2 tx-3 tx-4], timeline.events.map { |event| event["id"] }
    assert_equal "tx-1", timeline.newest_event_id
    assert timeline.pagination_complete
    assert_empty timeline.warnings
    assert_equal({ "newest_event_id" => "tx-1", "backfill_cursor" => "page-5" }, timeline.cursors["timelineTransactions"])
  end

  test "fills a gap of new events larger than the page budget down to the previous newest event" do
    stub_timeline_pages(
      nil => [ "tx-5", "2026-08-05", "page-2" ],
      "page-2" => [ "tx-4", "2026-08-04", "page-3" ],
      "page-3" => [ "tx-3", "2026-08-03", "page-4" ],
      "page-4" => [ "tx-2", "2026-08-02", "page-5" ],
      "page-5" => [ "tx-1", "2026-08-01", "page-6" ]
    )

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 2,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-2" } }
    )

    assert_equal %w[tx-5 tx-4 tx-3 tx-2], timeline.events.map { |event| event["id"] }
    assert timeline.pagination_complete
    assert_empty timeline.warnings
    assert_equal({ "newest_event_id" => "tx-5" }, timeline.cursors["timelineTransactions"])
  end

  test "continues the history backfill and finishes at the end of the topic" do
    stub_timeline_pages(
      nil => [ "tx-new", "2026-08-03", "page-2" ],
      "page-2" => [ "tx-known", "2026-08-02", "page-3" ],
      "page-9" => [ "tx-old", "2026-08-01", nil ]
    )

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 2,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9", "backfill_failures" => 2 } }
    )

    assert_equal %w[tx-new tx-known tx-old], timeline.events.map { |event| event["id"] }
    assert_equal "tx-new", timeline.newest_event_id
    assert timeline.pagination_complete
    assert_empty timeline.warnings
    assert_equal({ "newest_event_id" => "tx-new" }, timeline.cursors["timelineTransactions"])
  end

  test "backfills the activity log independently of transactions" do
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      case [ payload[:type], payload[:after] ]
      when [ "timelineActivityLog", nil ]
        { "items" => [ { "id" => "act-known", "timestamp" => "2026-08-02" } ], "cursors" => { "after" => "act-2" } }
      when [ "timelineActivityLog", "act-9" ]
        { "items" => [ { "id" => "act-old", "timestamp" => "2026-07-01" } ], "cursors" => { "after" => "act-10" } }
      when [ "timelineActivityLog", "act-10" ]
        { "items" => [ { "id" => "act-older", "timestamp" => "2026-06-01" } ], "cursors" => {} }
      else
        { "items" => [ { "id" => "tx-known", "timestamp" => "2026-08-03" } ], "cursors" => {} }
      end
    end

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 2,
      timeline_cursors: {
        "timelineTransactions" => { "newest_event_id" => "tx-known" },
        "timelineActivityLog" => { "newest_event_id" => "act-known", "backfill_cursor" => "act-9" }
      }
    )

    assert_equal %w[tx-known act-known act-old act-older], timeline.events.map { |event| event["id"] }
    assert_equal({ "newest_event_id" => "act-known" }, timeline.cursors["timelineActivityLog"])
    assert_equal({ "newest_event_id" => "tx-known" }, timeline.cursors["timelineTransactions"])
  end

  test "reports which topic fetched each event" do
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      case payload[:type]
      when "timelineActivityLog" then { "items" => [ { "id" => "act-1", "timestamp" => "2026-08-02" } ], "cursors" => {} }
      else { "items" => [ { "id" => "tx-1", "timestamp" => "2026-08-03" }, { "timestamp" => "2026-08-01" } ], "cursors" => {} }
      end
    end

    timeline = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: nil, max_pages: 2)

    assert_equal({ "timelineTransactions" => [ "tx-1" ], "timelineActivityLog" => [ "act-1" ] }, timeline.topic_event_ids)
  end

  test "stops the history backfill only for the given topics" do
    cursors = {
      "timelineTransactions" => { "newest_event_id" => "tx-1", "backfill_cursor" => "page-9" },
      "timelineActivityLog" => { "newest_event_id" => "act-1", "backfill_cursor" => "act-9" }
    }

    stopped = Provider::TradeRepublicClient.stop_timeline_history_backfills(cursors, topics: [ "timelineTransactions" ])

    assert_equal({ "timelineTransactions" => { "newest_event_id" => "tx-1" }, "timelineActivityLog" => cursors["timelineActivityLog"] }, stopped)
  end

  test "stops each topic at its own newest event" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      requested << [ payload[:type], payload[:after] ]
      id = payload[:type] == "timelineTransactions" ? "tx-known" : "act-known"
      { "items" => [ { "id" => id, "timestamp" => "2026-08-02" } ], "cursors" => { "after" => "more" } }
    end

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: "act-known",
      max_pages: 50,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known" } }
    )

    assert timeline.pagination_complete
    assert_equal [ [ "timelineTransactions", nil ], [ "timelineActivityLog", nil ] ], requested
  end

  test "keeps the backfill cursor when the backfill page fails" do
    stub_failing_backfill_page

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 2,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }
    )

    assert timeline.pagination_complete
    assert_includes timeline.warnings, "timeline history backfill failed for timelineTransactions (ProviderUnavailable)"
    assert_equal(
      { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9", "backfill_failures" => 1 },
      timeline.cursors["timelineTransactions"]
    )
  end

  test "keeps the pages read before a backfill page fails and resumes at that page" do
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      next { "items" => [], "cursors" => {} } unless payload[:type] == "timelineTransactions"

      case payload[:after]
      when nil then { "items" => [ { "id" => "tx-known", "timestamp" => "2026-08-03" } ], "cursors" => {} }
      when "page-9" then { "items" => [ { "id" => "tx-old", "timestamp" => "2026-08-02" } ], "cursors" => { "after" => "page-10" } }
      else raise Provider::TradeRepublicClient::ProviderUnavailable, "subscription failed"
      end
    end
    failures = Provider::TradeRepublicClient::MAX_TIMELINE_BACKFILL_FAILURES - 1

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 5,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9", "backfill_failures" => failures } }
    )

    assert_equal %w[tx-known tx-old], timeline.events.map { |event| event["id"] }
    assert_includes timeline.warnings, "timeline history backfill failed for timelineTransactions (ProviderUnavailable)"
    # Moving forward restarts the failure count, so the backfill is not abandoned.
    assert_equal(
      { "newest_event_id" => "tx-known", "backfill_cursor" => "page-10", "backfill_failures" => 1 },
      timeline.cursors["timelineTransactions"]
    )
  end

  test "abandons a backfill that keeps failing" do
    stub_failing_backfill_page
    failures = Provider::TradeRepublicClient::MAX_TIMELINE_BACKFILL_FAILURES - 1

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 2,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9", "backfill_failures" => failures } }
    )

    assert_includes timeline.warnings,
      "timeline history backfill for timelineTransactions abandoned after #{failures + 1} failed attempts (ProviderUnavailable)"
    assert_equal({ "newest_event_id" => "tx-known" }, timeline.cursors["timelineTransactions"])
  end

  test "reports a websocket failure in the backfill as an interruption" do
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      raise Provider::TradeRepublicClient::TransientProviderError, "busy" if payload[:after] == "page-9"

      { "items" => [ { "id" => "tx-known", "timestamp" => "2026-08-02" } ], "cursors" => {} }
    end

    error = assert_raises(Provider::TradeRepublicClient::TimelineBackfillInterrupted) do
      @client.send(
        :collect_all_timeline,
        Object.new,
        known_newest_event_id: nil,
        max_pages: 2,
        timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }
      )
    end
    assert_equal "timelineTransactions", error.topic
    assert_equal "TransientProviderError", error.reason
    assert_equal "page-9", error.cursor
  end

  test "a sync marks a transfer from the reference account the account response lists, and returns no IBAN" do
    stub_sync_session(account: {
      cashAccount: { iban: "DE00 1111 1111 1111 1111 11", bic: "TRBKDEBBXXX", bankName: "Trade Republic", logoUrl: nil },
      referenceAccountList: [ { iban: "DE00 0000 0000 0000 0000 00", bic: nil, bankName: "Bank", logoUrl: nil } ]
    })
    helper = self
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      case payload[:type]
      when "timelineTransactions"
        { "items" => [ helper.send(:transfer_item, id: "transfer-own", event_type: "INCOMING_TRANSFER") ], "cursors" => {} }
      when "timelineDetailV2" then helper.send(:transfer_detail, note: nil)
      else { "items" => [], "cursors" => {} }
      end
    end

    result = @client.sync(session_txt: "session")

    transfer = result["events"].find { |event| event["id"] == "transfer-own" }
    assert_equal "reference_account", transfer.dig("detail", Provider::TradeRepublicClient::COUNTERPARTY_KEY)
    assert_not_includes result["warnings"], Provider::TradeRepublicClient::NO_REFERENCE_ACCOUNTS_WARNING
    assert_no_match(/DE00\s?(0000|1111)/, result.data.to_json)
  end

  test "a sync whose account response lists no reference account leaves transfers unchecked and warns" do
    stub_sync_session
    helper = self
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      case payload[:type]
      when "timelineTransactions"
        { "items" => [ helper.send(:transfer_item, id: "transfer-own", event_type: "INCOMING_TRANSFER") ], "cursors" => {} }
      when "timelineDetailV2" then helper.send(:transfer_detail, note: nil)
      else { "items" => [], "cursors" => {} }
      end
    end

    result = @client.sync(session_txt: "session")

    transfer = result["events"].find { |event| event["id"] == "transfer-own" }
    assert_not transfer["detail"].key?(Provider::TradeRepublicClient::COUNTERPARTY_CHECKED_AT_KEY)
    assert_equal 1, result["warnings"].count(Provider::TradeRepublicClient::NO_REFERENCE_ACCOUNTS_WARNING)
  end

  test "retries the sync without a backfill that times out and counts the failure" do
    stub_sync_session
    @client.stubs(:sleep_for)
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      next { "items" => [], "cursors" => {} } unless payload[:type] == "timelineTransactions"

      requested << payload[:after]
      raise Provider::TradeRepublicClient::Timeout, "timeout" if payload[:after] == "page-9"

      { "items" => [ { "id" => "tx-known", "timestamp" => "2026-08-02" } ], "cursors" => {} }
    end

    result = @client.sync(
      session_txt: "session",
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }
    )

    assert_equal [ nil, "page-9", nil ], requested
    assert_includes result["warnings"], "timeline history backfill failed for timelineTransactions (Timeout)"
    assert_equal(
      { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9", "backfill_failures" => 1 },
      result["timeline_cursors"]["timelineTransactions"]
    )
  end

  test "still runs the other topic's backfill when the sync is retried after an interruption" do
    stub_sync_session
    @client.stubs(:sleep_for)
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      requested << [ payload[:type], payload[:after] ]
      case [ payload[:type], payload[:after] ]
      when [ "timelineTransactions", "page-9" ] then raise Provider::TradeRepublicClient::Timeout, "timeout"
      when [ "timelineActivityLog", "act-page-9" ] then { "items" => [ { "id" => "act-old", "timestamp" => "2026-08-01" } ], "cursors" => {} }
      when [ "timelineTransactions", nil ] then { "items" => [ { "id" => "tx-known", "timestamp" => "2026-08-02" } ], "cursors" => {} }
      when [ "timelineActivityLog", nil ] then { "items" => [ { "id" => "act-known", "timestamp" => "2026-08-02" } ], "cursors" => {} }
      else { "items" => [], "cursors" => {} }
      end
    end

    result = @client.sync(
      session_txt: "session",
      timeline_cursors: {
        "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" },
        "timelineActivityLog" => { "newest_event_id" => "act-known", "backfill_cursor" => "act-page-9" }
      }
    )

    assert_includes requested, [ "timelineActivityLog", "act-page-9" ]
    assert_includes result["events"].map { |event| event["id"] }, "act-old"
    assert_equal({ "newest_event_id" => "act-known" }, result["timeline_cursors"]["timelineActivityLog"])
    assert_equal(
      { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9", "backfill_failures" => 1 },
      result["timeline_cursors"]["timelineTransactions"]
    )
  end

  test "keeps the pages read before the websocket fails in the backfill" do
    stub_sync_session
    @client.stubs(:sleep_for)
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      next { "items" => [], "cursors" => {} } unless payload[:type] == "timelineTransactions"

      requested << payload[:after]
      case payload[:after]
      when nil then { "items" => [ { "id" => "tx-known", "timestamp" => "2026-08-03" } ], "cursors" => {} }
      when "page-9" then { "items" => [ { "id" => "tx-old", "timestamp" => "2026-08-02" } ], "cursors" => { "after" => "page-10" } }
      else raise Provider::TradeRepublicClient::Timeout, "timeout"
      end
    end

    result = @client.sync(
      session_txt: "session",
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }
    )

    assert_equal [ nil, "page-9", "page-10", nil ], requested
    assert_equal %w[tx-known tx-old], result["events"].map { |event| event["id"] }
    assert_equal(
      { "newest_event_id" => "tx-known", "backfill_cursor" => "page-10", "backfill_failures" => 1 },
      result["timeline_cursors"]["timelineTransactions"]
    )
  end

  test "replaces a running history backfill with one that reads to the end of the topic" do
    stub_timeline_pages(
      nil => [ "tx-5", "2026-08-05", "page-2" ],
      "page-2" => [ "tx-4", "2026-08-04", "page-3" ],
      "page-3" => [ "tx-3", "2026-08-03", "page-4" ],
      "page-4" => [ "tx-2", "2026-08-02", "page-5" ]
    )

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 2,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-2", "backfill_cursor" => "page-old" } }
    )

    assert_equal %w[tx-5 tx-4 tx-3 tx-2], timeline.events.map { |event| event["id"] }
    assert_equal({ "newest_event_id" => "tx-5", "backfill_cursor" => "page-5" }, timeline.cursors["timelineTransactions"])
  end

  test "replaces a running gap backfill with one that keeps its stop event" do
    stub_timeline_pages(
      nil => [ "tx-7", "2026-08-07", "page-2" ],
      "page-2" => [ "tx-6", "2026-08-06", "page-3" ],
      "page-3" => [ "tx-5", "2026-08-05", "page-4" ],
      "page-4" => [ "tx-4", "2026-08-04", "page-5" ]
    )

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 2,
      timeline_cursors: {
        "timelineTransactions" => { "newest_event_id" => "tx-4", "backfill_cursor" => "page-old", "backfill_stop_event_id" => "tx-1" }
      }
    )

    assert_equal %w[tx-7 tx-6 tx-5 tx-4], timeline.events.map { |event| event["id"] }
    assert_equal(
      { "newest_event_id" => "tx-7", "backfill_cursor" => "page-5", "backfill_stop_event_id" => "tx-1" },
      timeline.cursors["timelineTransactions"]
    )
  end

  test "seeds each topic from the item newest event before it has its own" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      requested << [ payload[:type], payload[:after] ]
      { "items" => [ { "id" => "evt-new", "timestamp" => "2026-08-03" }, { "id" => "evt-known", "timestamp" => "2026-08-02" } ], "cursors" => { "after" => "more" } }
    end

    timeline = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: "evt-known", max_pages: 50)

    assert_equal [ [ "timelineTransactions", nil ], [ "timelineActivityLog", nil ] ], requested
    assert_equal(
      { "timelineTransactions" => { "newest_event_id" => "evt-new" }, "timelineActivityLog" => { "newest_event_id" => "evt-new" } },
      timeline.cursors
    )
  end

  test "reads nothing and keeps the stored state without a page budget" do
    @client.define_singleton_method(:subscribe) { |*| raise "unexpected subscription" }
    stored = { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }

    timeline = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: nil, max_pages: 0, timeline_cursors: stored)

    refute timeline.pagination_complete
    assert_equal stored, timeline.cursors
  end

  test "keeps the backfill position when its pagination stalls" do
    stub_timeline_pages(
      nil => [ "tx-known", "2026-08-03", nil ],
      "page-9" => [ "tx-old", "2026-08-02", "page-10" ],
      "page-10" => [ "tx-older", "2026-08-01", "page-10" ]
    )

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 5,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }
    )

    assert_equal %w[tx-known tx-old tx-older], timeline.events.map { |event| event["id"] }
    assert_includes timeline.warnings, "timeline pagination cursor repeated for timelineTransactions"
    assert_equal(
      { "newest_event_id" => "tx-known", "backfill_cursor" => "page-10", "backfill_failures" => 1 },
      timeline.cursors["timelineTransactions"]
    )
  end

  test "follows an empty page that still has a next cursor" do
    stub_timeline_pages(
      nil => [ "tx-known", "2026-08-03", nil ],
      "page-9" => [ nil, nil, "page-10" ],
      "page-10" => [ "tx-old", "2026-08-01", nil ]
    )

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 5,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }
    )

    assert_equal %w[tx-known tx-old], timeline.events.map { |event| event["id"] }
    assert_equal({ "newest_event_id" => "tx-known" }, timeline.cursors["timelineTransactions"])
  end

  test "keeps the stored state when the newest pages stall" do
    stub_timeline_pages(
      nil => [ "tx-2", "2026-08-03", "page-2" ],
      "page-2" => [ "tx-1", "2026-08-02", "page-2" ],
      "page-9" => [ "tx-old", "2026-08-01", nil ]
    )

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 5,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-0", "backfill_cursor" => "page-9" } }
    )

    refute timeline.pagination_complete
    assert_equal %w[tx-2 tx-1 tx-old], timeline.events.map { |event| event["id"] }
    assert_equal({ "newest_event_id" => "tx-0" }, timeline.cursors["timelineTransactions"])
  end

  test "does not store a cursor that is too long to persist" do
    long_cursor = "x" * (Provider::TradeRepublicClient::MAX_TIMELINE_CURSOR_LENGTH + 1)
    stub_timeline_pages(nil => [ "tx-1", "2026-08-02", long_cursor ])

    timeline = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: nil, max_pages: 1)

    assert_includes timeline.warnings, "timeline pagination cursor for timelineTransactions cannot be stored; older history is not imported"
    assert_equal({ "newest_event_id" => "tx-1" }, timeline.cursors["timelineTransactions"])
  end

  test "does not store a cursor that stalls the backfill and is too long to persist" do
    long_cursor = "x" * (Provider::TradeRepublicClient::MAX_TIMELINE_CURSOR_LENGTH + 1)
    stub_timeline_pages(
      nil => [ "tx-known", "2026-08-03", nil ],
      "page-9" => [ "tx-old", "2026-08-02", long_cursor ],
      long_cursor => [ "tx-older", "2026-08-01", long_cursor ]
    )

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: nil,
      max_pages: 5,
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }
    )

    assert_includes timeline.warnings, "timeline pagination cursor for timelineTransactions cannot be stored; older history is not imported"
    assert_equal({ "newest_event_id" => "tx-known" }, timeline.cursors["timelineTransactions"])
  end

  test "stores integer cursors but not structured ones" do
    stub_timeline_pages(nil => [ "tx-1", "2026-08-02", 7 ], 7 => [ "tx-0", "2026-08-01", 8 ])

    timeline = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: nil, max_pages: 1)

    assert_equal({ "newest_event_id" => "tx-1", "backfill_cursor" => 8 }, timeline.cursors["timelineTransactions"])

    stub_timeline_pages(nil => [ "tx-1", "2026-08-02", { "offset" => 1 } ])

    timeline = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: nil, max_pages: 1)

    assert_includes timeline.warnings, "timeline pagination cursor for timelineTransactions cannot be stored; older history is not imported"
    assert_equal({ "newest_event_id" => "tx-1" }, timeline.cursors["timelineTransactions"])
  end

  test "sync resumes the stored history backfill" do
    stub_sync_session
    stub_timeline_pages(
      nil => [ "tx-known", "2026-08-03", nil ],
      "page-9" => [ "tx-old", "2026-08-01", nil ]
    )

    result = @client.sync(
      session_txt: "session",
      timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "tx-known", "backfill_cursor" => "page-9" } }
    )

    assert_equal %w[tx-known tx-old], result["events"].map { |event| event["id"] }
    assert_equal({ "timelineTransactions" => { "newest_event_id" => "tx-known" } }, result["timeline_cursors"])
  end

  test "sync returns the timeline cursors for the importer" do
    stub_sync_session
    stub_timeline_pages(
      nil => [ "tx-1", "2026-08-02", "page-2" ],
      "page-2" => [ "tx-0", "2026-08-01", nil ]
    )

    result = @client.sync(session_txt: "session", timeline_max_pages: 1)

    assert_equal "success", result["domain_statuses"]["timeline"]
    assert_equal %w[tx-1 tx-0], result["events"].map { |event| event["id"] }
    assert_equal({ "timelineTransactions" => { "newest_event_id" => "tx-1" } }, result["timeline_cursors"])
  end

  test "sync returns the PEA positions and cash and tags events with their cash account" do
    stub_sync_session
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      requested << payload
      case payload[:type]
      when "accountPairs"
        {
          "accounts" => [
            { "securitiesAccountNumber" => "SEC-1", "cashAccountNumber" => "CASH-1", "productType" => "DEFAULT", "currency" => "EUR", "accountAccessType" => "OWNER" },
            { "securitiesAccountNumber" => "SEC-PEA", "cashAccountNumber" => "CASH-PEA", "productType" => "TAX_WRAPPER", "currency" => "EUR", "accountAccessType" => "OWNER" }
          ]
        }
      when "cash"
        if payload[:accountNumber] == "CASH-PEA"
          [ { "accountNumber" => "CASH-PEA", "currencyId" => "EUR", "amount" => 40.5 } ]
        else
          [ { "accountNumber" => "CASH-1", "currencyId" => "EUR", "amount" => 100 } ]
        end
      when "compactPortfolioByType"
        { "categories" => [] }
      when "timelineTransactions"
        { "items" => [ { "id" => "tx-pea", "timestamp" => "2026-11-01", "eventType" => "PEA_DEPOSIT_DEBIT", "cashAccountNumber" => "CASH-1" } ], "cursors" => {} }
      else
        { "items" => [], "cursors" => {} }
      end
    end

    result = @client.sync(session_txt: "session")

    assert_includes requested, { type: "compactPortfolioByType", secAccNo: "SEC-PEA" }
    assert_equal "CASH-1", result["account"]["cash_account_id"]
    wrapper = result["tax_wrapper_accounts"].sole
    assert_equal "SEC-PEA", wrapper["securities_account_id"]
    assert_equal "CASH-PEA", wrapper["cash_account_id"]
    assert_equal "40.5", wrapper.dig("cash", "amount")
    assert_equal "EUR", wrapper.dig("cash", "currency")
    assert_equal({ "cash" => "success", "portfolio" => "success" }, wrapper["domain_statuses"])
    assert_equal "CASH-1", result["events"].find { |event| event["id"] == "tx-pea" }["cashAccountNumber"]
  end

  test "sync skips tax wrappers the login does not own and keeps going without account pairs" do
    stub_sync_session
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      case payload[:type]
      when "accountPairs"
        { "accounts" => [ { "securitiesAccountNumber" => "SEC-CHILD", "cashAccountNumber" => "CASH-CHILD", "productType" => "TAX_WRAPPER", "accountAccessType" => "GUARDIAN" } ] }
      else
        { "items" => [], "cursors" => {} }
      end
    end

    assert_equal [], @client.sync(session_txt: "session")["tax_wrapper_accounts"]

    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      raise Provider::TradeRepublicClient::ProviderUnavailable, "subscription failed" if payload[:type] == "accountPairs"

      { "items" => [], "cursors" => {} }
    end

    result = @client.sync(session_txt: "session")

    assert_equal [], result["tax_wrapper_accounts"]
    assert_includes result["warnings"], "account pairs fetch failed"
  end

  test "recognizes QR login pending state" do
    pending = { "challenge_id" => "challenge-1", "session_blob" => "session=1", "expires_at" => 1.minute.from_now.iso8601 }
    encoded = Base64.strict_encode64(JSON.generate(pending))

    assert @client.qr_login?(pending_login_b64: encoded)
    assert_equal "qr_pending", @client.login_stage(pending_login_b64: encoded)
  end

  test "an abandoned QR login is expired once its challenge lapsed" do
    pending = { "challenge_id" => "challenge-1", "session_blob" => "session=1", "expires_at" => 1.minute.ago.iso8601 }
    encoded = Base64.strict_encode64(JSON.generate(pending))

    assert_raises(Provider::TradeRepublicClient::LoginExpired) { @client.login_stage(pending_login_b64: encoded) }
  end

  test "rotates the QR payload and token expiry while polling" do
    response_class = Struct.new(:code, :body) do
      def is_a?(klass)
        return true if klass == Net::HTTPSuccess

        super
      end
    end
    session = mock
    session.stubs(:login_headers).returns({})
    session.stubs(:cookies_blob).returns('{"JSESSIONID":"rotated"}')
    session.expects(:get).with(regexp_matches(%r{/qr-challenges/}), headers: {}).returns(
      response_class.new("200", {
        "status" => "PENDING",
        "qrCodePayload" => "https://trade-republic.example/rotated-token",
        "qrCodeTokenExpiresAt" => 10.seconds.from_now.iso8601
      }.to_json)
    )
    @client.define_singleton_method(:new_session) { |session_blob:| session }

    pending = {
      "challenge_id" => "challenge-1",
      "session_blob" => "session=1",
      "expires_at" => 1.minute.from_now.iso8601,
      "qr_code_payload" => "https://trade-republic.example/old-token",
      "qr_code_token_expires_at" => 1.second.ago.iso8601
    }

    result = @client.poll_qr_login(pending_login_b64: Base64.strict_encode64(JSON.generate(pending)))
    next_pending = JSON.parse(Base64.strict_decode64(result.data.fetch("pending_login_b64")))

    assert_equal "https://trade-republic.example/rotated-token", result.data["qr_code_payload"]
    assert_equal next_pending["qr_code_token_expires_at"], result.data["qr_code_token_expires_at"]
    assert_equal "https://trade-republic.example/rotated-token", next_pending["qr_code_payload"]
    assert_equal '{"JSESSIONID":"rotated"}', next_pending["session_blob"]
  end

  test "follows the login process instead of the scanned QR challenge" do
    response_class = Struct.new(:code, :body) do
      def is_a?(klass)
        return true if klass == Net::HTTPSuccess

        super
      end
    end
    session = mock
    session.stubs(:login_headers).returns({})
    process_poll = states("process_poll").starts_as("before")
    session.stubs(:cookies_blob).returns('{"JSESSIONID":"before-poll"}').when(process_poll.is("before"))
    session.stubs(:cookies_blob).returns('{"JSESSIONID":"after-poll"}').when(process_poll.is("after"))
    session.expects(:get).with(regexp_matches(%r{/qr-challenges/}), headers: {}).never
    session.expects(:get).with("/api/v2/auth/web/login/processes/process-1", headers: {}).returns(
      response_class.new("200", { "status" => "PENDING" }.to_json)
    ).then(process_poll.is("after"))
    @client.define_singleton_method(:new_session) { |session_blob:| session }

    pending = {
      "challenge_id" => "challenge-1",
      "process_id" => "process-1",
      "session_blob" => "session=1",
      "expires_at" => 1.minute.from_now.iso8601
    }

    result = @client.poll_qr_login(pending_login_b64: Base64.strict_encode64(JSON.generate(pending)))
    next_pending = JSON.parse(Base64.strict_decode64(result.data.fetch("pending_login_b64")))

    assert_equal "pending", result.data["status"]
    assert_equal "process-1", next_pending["process_id"]
    assert_equal '{"JSESSIONID":"after-poll"}', next_pending["session_blob"]
  end

  test "preserves QR login process after retryable first process request failure" do
    response_class = Struct.new(:code, :body) do
      def is_a?(klass)
        return code.to_i.between?(200, 299) if klass == Net::HTTPSuccess

        super
      end
    end
    session = mock
    session.stubs(:login_headers).returns({})
    process_poll = states("process_poll").starts_as("before")
    session.stubs(:cookies_blob).returns('{"JSESSIONID":"after-scan"}').when(process_poll.is("before"))
    session.stubs(:cookies_blob).returns('{"JSESSIONID":"after-poll"}').when(process_poll.is("after"))
    session.expects(:get).with(regexp_matches(%r{/qr-challenges/}), headers: {}).returns(
      response_class.new("200", { "processId" => "process-1" }.to_json)
    )
    session.expects(:get).with("/api/v2/auth/web/login/processes/process-1", headers: {}).returns(
      response_class.new("503", {}.to_json)
    ).then(process_poll.is("after"))
    @client.define_singleton_method(:new_session) { |session_blob:| session }

    pending = {
      "challenge_id" => "challenge-1",
      "session_blob" => "session=1",
      "expires_at" => 1.minute.from_now.iso8601
    }

    error = assert_raises(Provider::TradeRepublicClient::TransientProviderError) do
      @client.poll_qr_login(pending_login_b64: Base64.strict_encode64(JSON.generate(pending)))
    end
    next_pending = JSON.parse(Base64.strict_decode64(error.pending_login_b64))

    assert_equal "process-1", next_pending["process_id"]
    assert_equal '{"JSESSIONID":"after-poll"}', next_pending["session_blob"]
  end

  test "preserves QR login process after retryable account check failure" do
    response_class = Struct.new(:code, :body) do
      def is_a?(klass)
        return code.to_i.between?(200, 299) if klass == Net::HTTPSuccess

        super
      end
    end
    session = mock
    session.stubs(:login_headers).returns({})
    account_check = states("account_check").starts_as("before")
    session.stubs(:cookies_blob).returns('{"JSESSIONID":"after-scan"}').when(account_check.is("before"))
    session.stubs(:cookies_blob).returns('{"JSESSIONID":"after-account"}').when(account_check.is("after"))
    session.expects(:get).with(regexp_matches(%r{/qr-challenges/}), headers: {}).returns(
      response_class.new("200", { "processId" => "process-1" }.to_json)
    )
    session.expects(:get).with("/api/v2/auth/web/login/processes/process-1", headers: {}).returns(
      response_class.new("200", { "status" => "CONFIRMED" }.to_json)
    )
    session.expects(:get).with("/api/v2/auth/account", headers: {}).returns(
      response_class.new("503", {}.to_json)
    ).then(account_check.is("after"))
    @client.define_singleton_method(:new_session) { |session_blob:| session }

    pending = {
      "challenge_id" => "challenge-1",
      "session_blob" => "session=1",
      "expires_at" => 1.minute.from_now.iso8601
    }

    error = assert_raises(Provider::TradeRepublicClient::TransientProviderError) do
      @client.poll_qr_login(pending_login_b64: Base64.strict_encode64(JSON.generate(pending)))
    end
    next_pending = JSON.parse(Base64.strict_decode64(error.pending_login_b64))

    assert_equal "process-1", next_pending["process_id"]
    assert_equal '{"JSESSIONID":"after-account"}', next_pending["session_blob"]
  end

  test "recognizes Trade Republic approval states from state or status" do
    %w[APPROVED CONFIRMED COMPLETED SUCCESS OK DONE].each do |state|
      assert @client.send(:login_process_completed?, { "state" => state })
      assert @client.send(:login_process_completed?, { "status" => state })
    end

    assert @client.send(:login_process_completed?, { "state" => "pending", "status" => "approved" })
    assert @client.send(:login_process_completed?, { "statusCode" => "completed" })
    refute @client.send(:login_process_completed?, { "state" => "PENDING" })
  end

  test "extracts cash from nested money payloads" do
    payload = { "cash" => { "available" => { "value" => "123.45", "currency" => "EUR" } } }

    assert_equal "123.45", @client.send(:money_amount, payload).to_s
    assert_equal "EUR", @client.send(:money_currency, payload)
  end

  test "extracts cash from money payloads that report currencyId" do
    payload = [ { "accountNumber" => "DE123", "currencyId" => "EUR", "amount" => "123.45" } ]

    assert_equal "123.45", @client.send(:money_amount, payload).to_s
    assert_equal "EUR", @client.send(:money_currency, payload)
  end

  test "keeps positions when Trade Republic has no supported ticker price" do
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      raise Provider::TradeRepublicClient::ProviderUnavailable if payload[:id].end_with?(".LSX")

      { "last" => { "price" => "250.00" } }
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "cryptos", "positions" => [
          { "instrumentId" => "XF000BTC0017", "name" => "Bitcoin", "netSize" => "0.1" }
        ] }
      ]
    })

    assert_equal "crypto_wallet", positions.first["category"]
    assert_equal "250.00", positions.first["price"]
    assert_empty warnings
  end

  test "preserves an unpriced position for category visibility" do
    @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
      raise Provider::TradeRepublicClient::ProviderUnavailable
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "cryptos", "positions" => [
          { "instrumentId" => "XF000ETH0019", "name" => "Ethereum", "netSize" => "1.5" }
        ] }
      ]
    })

    assert_equal({
      "isin" => "XF000ETH0019",
      "name" => "Ethereum",
      "category" => "crypto_wallet",
      "quantity" => "1.5"
    }, positions.first)
    assert_equal [ "price unavailable for XF000ETH0019; position kept without valuation" ], warnings
  end

  test "preserves a position when a ticker subscription times out" do
    @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
      raise Provider::TradeRepublicClient::Timeout, "ticker did not answer"
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "stocksAndETFs", "positions" => [
          { "instrumentId" => "LU3176111881", "name" => "ETF", "netSize" => "2.25" }
        ] }
      ]
    })

    assert_equal "2.25", positions.first["quantity"]
    assert_nil positions.first["price"]
    assert_equal [ "price unavailable for LU3176111881; position kept without valuation" ], warnings
  end

  test "falls back to average buy-in when private markets has no ticker" do
    @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
      raise Provider::TradeRepublicClient::ProviderUnavailable
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "privateMarkets", "positions" => [
          {
            "instrumentId" => "LU3176111881",
            "name" => "Private Equity",
            "netSize" => "1.01",
            "averageBuyIn" => "100.0"
          }
        ] }
      ]
    }, sec_acc_no: "0717713602")

    assert_empty warnings
    assert_equal "100.0", positions.first["price"]
    assert_equal "private_markets", positions.first["category"]
  end

  test "converts bond ticker prices from percent of par to a per-unit price" do
    @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
      { "last" => { "price" => "84.04" } }
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "bonds", "positions" => [
          {
            "instrumentId" => "IT0005377152",
            "name" => "Italy 3.1% Mar 2040",
            "netSize" => "2677.95",
            "averageBuyIn" => "0.93"
          }
        ] }
      ]
    })

    assert_empty warnings
    assert_equal "0.8404", positions.first["price"]
    assert_equal "2677.95", positions.first["quantity"]
    assert_equal "interest_products", positions.first["category"]
  end

  test "keeps bond positions without valuation when the ticker price is non-numeric" do
    @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
      { "last" => { "price" => "N/A" } }
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "bonds", "positions" => [
          { "instrumentId" => "IT0005377152", "name" => "Italy 3.1% Mar 2040", "netSize" => "2677.95" }
        ] }
      ]
    })

    assert_equal [ "price unavailable for IT0005377152; position kept without valuation" ], warnings
    assert_nil positions.first["price"]
    assert_equal "2677.95", positions.first["quantity"]
  end

  test "keeps positions without valuation when the ticker price is not finite" do
    [ [ "bonds", "NaN" ], [ "bonds", "Infinity" ], [ "stocksAndETFs", "-Infinity" ] ].each do |category, quote|
      @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
        { "last" => { "price" => quote } }
      end

      positions, warnings = @client.send(:normalize_positions, Object.new, {
        "categories" => [
          { "categoryType" => category, "positions" => [
            { "instrumentId" => "IT0005377152", "name" => "Instrument", "netSize" => "2677.95" }
          ] }
        ]
      })

      assert_equal [ "price unavailable for IT0005377152; position kept without valuation" ], warnings, quote
      assert_nil positions.first["price"], quote
      assert_equal "2677.95", positions.first["quantity"], quote
    end
  end

  test "does not convert private markets fallback prices for bonds" do
    @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
      raise Provider::TradeRepublicClient::ProviderUnavailable
    end
    @client.define_singleton_method(:private_markets_unit_prices) do |_websocket, _sec_acc_no|
      { "IT0005377152" => "0.8404" }
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "bonds", "positions" => [
          { "instrumentId" => "IT0005377152", "name" => "Italy 3.1% Mar 2040", "netSize" => "2677.95" }
        ] },
        { "categoryType" => "privateMarkets", "positions" => [
          { "instrumentId" => "LU3176111881", "name" => "Private Equity", "netSize" => "1.01", "averageBuyIn" => "100.0" }
        ] }
      ]
    }, sec_acc_no: "0717713602")

    assert_empty warnings
    assert_equal "0.8404", positions.find { |p| p["isin"] == "IT0005377152" }["price"]
  end

  test "prefers homeInstrumentExchange ticker before the hardcoded exchange list" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      requested << payload
      case payload[:type]
      when "homeInstrumentExchange"
        { "exchangeId" => "XETR" }
      when "ticker"
        if payload[:id] == "DE000BASF111.XETR"
          { "last" => { "price" => "45.12" } }
        else
          raise Provider::TradeRepublicClient::ProviderUnavailable
        end
      else
        {}
      end
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "stocksAndETFs", "positions" => [
          { "instrumentId" => "DE000BASF111", "name" => "BASF", "netSize" => "2" }
        ] }
      ]
    })

    assert_empty warnings
    assert_equal "45.12", positions.first["price"]
    assert requested.any? { |p| p[:type] == "homeInstrumentExchange" }
    assert requested.any? { |p| p[:type] == "ticker" && p[:id] == "DE000BASF111.XETR" }
    assert requested.none? { |p| p[:type] == "ticker" && p[:id].to_s.end_with?(".LSX") }
  end

  test "merges a privateMarketsPositions unit price when ticker feeds are empty" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      case payload[:type]
      when "privateMarketsPositions"
        {
          "positions" => [
            {
              "instrumentId" => "LU3176111881",
              "netSize" => "1.01",
              "unitPrice" => "108.50"
            }
          ]
        }
      else
        raise Provider::TradeRepublicClient::ProviderUnavailable
      end
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "privateMarkets", "positions" => [
          {
            "instrumentId" => "LU3176111881",
            "name" => "Private Equity",
            "netSize" => "1.01",
            "averageBuyIn" => "100.0"
          }
        ] }
      ]
    }, sec_acc_no: "0717713602")

    assert_empty warnings
    assert_equal "108.50", positions.first["price"]
  end

  test "tolerates a rejected privateMarketsPositions subscription" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      if payload[:type] == "privateMarketsPositions"
        raise Provider::TradeRepublicClient::ProviderUnavailable, "no private markets sleeve"
      end

      raise Provider::TradeRepublicClient::ProviderUnavailable
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "privateMarkets", "positions" => [
          {
            "instrumentId" => "LU3176111881",
            "name" => "Private Equity",
            "netSize" => "1.01",
            "averageBuyIn" => "100.0"
          }
        ] }
      ]
    }, sec_acc_no: "0717713602")

    assert_empty warnings
    assert_equal "100.0", positions.first["price"]
  end

  test "maps Google Pay inbound payments to deposits" do
    assert_equal "PAYMENT_RECEIVED",
      Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES["PAYMENT_INBOUND_GOOGLE_PAY"]
    assert_equal :financial, Provider::TradeRepublicTimelineEvent.classify(
      "eventType" => "PAYMENT_INBOUND_GOOGLE_PAY",
      "title" => "Cash in"
    )
  end

  test "maps card funding, card credit and stamp duty events to cash categories" do
    categories = Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES
    assert_equal "POC_CREATED", categories["CARD_AFT"]
    assert_equal "PAYMENT_RECEIVED", categories["CARD_OCT"]
    assert_equal "POC_CREATED", categories["STAMP_DUTY_TAX_PAID"]

    %w[CARD_AFT CARD_OCT STAMP_DUTY_TAX_PAID].each do |event_type|
      assert_equal :financial, Provider::TradeRepublicTimelineEvent.classify("eventType" => event_type), event_type
    end
  end

  test "maps securities transfers to order executions so their detail is fetched" do
    categories = Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES
    assert_equal "orderExecution", categories["SSP_SECURITIES_TRANSFER_INCOMING"]
    assert_equal "orderExecution", categories["SSP_SECURITIES_TRANSFER_OUTGOING"]

    %w[SSP_SECURITIES_TRANSFER_INCOMING SSP_SECURITIES_TRANSFER_OUTGOING].each do |event_type|
      assert_equal :financial, Provider::TradeRepublicTimelineEvent.classify("eventType" => event_type), event_type
      assert Provider::TradeRepublicClient.requires_trade_detail?("eventType" => event_type), event_type
    end
  end

  test "maps the pre-determined tax base to a cash outflow and leaves the older securities transfer unmapped" do
    categories = Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES
    assert_equal "POC_CREATED", categories["PRE_DETERMINED_TAX_BASE"]
    assert_equal :financial, Provider::TradeRepublicTimelineEvent.classify("eventType" => "PRE_DETERMINED_TAX_BASE")
    assert_not Provider::TradeRepublicClient.requires_trade_detail?("eventType" => "PRE_DETERMINED_TAX_BASE")

    assert_not categories.key?("ACCOUNT_TRANSFER_INCOMING")
    assert_equal :unknown, Provider::TradeRepublicTimelineEvent.classify("eventType" => "ACCOUNT_TRANSFER_INCOMING")
    assert_not Provider::TradeRepublicClient.requires_trade_detail?("eventType" => "ACCOUNT_TRANSFER_INCOMING")
  end

  test "an older securities transfer stays unknown and needs no detail even when a copy carries an order execution category" do
    event = {
      "id" => "evt_old_cat", "eventType" => "ACCOUNT_TRANSFER_INCOMING", "category" => "orderExecution",
      "title" => "Fund", "subtitle" => "Securities transfer", "status" => "EXECUTED"
    }

    assert_equal :unknown, Provider::TradeRepublicTimelineEvent.classify(event)
    assert_not Provider::TradeRepublicTimelineEvent.importable?(event)
    assert_not Provider::TradeRepublicClient.incomplete_trade_detail_event?(event)
    assert_match(/add it manually/, Provider::TradeRepublicTimelineEvent.unsupported_reason(event))
  end

  test "a pre-determined tax base keeps the debit from the timeline item, and a detail with tax breakdown tables still reads the total" do
    item = {
      "id" => "evt_tax_base", "eventType" => "PRE_DETERMINED_TAX_BASE", "title" => "Fund",
      "subtitle" => "Pre-Determined Tax Base", "status" => "EXECUTED", "amount" => { "value" => -12.34, "currency" => "EUR" }
    }
    event = @client.send(:build_skeleton_event, item)
    assert_equal "POC_CREATED", event["category"]
    assert_equal(-12.34, event.dig("detail", "amount"))

    row = ->(title, text) { { "title" => title, "detail" => { "text" => text } } }
    raw = {
      "sections" => [
        { "title" => "Overview", "data" => [ row.call("Event", "Pre-Determined Tax Base"), row.call("Asset", "Fund") ] },
        { "title" => "Transaction", "data" => [ row.call("Shares", "20"), row.call("Tax", "€12.34"), row.call("Total", "€12.34") ] },
        { "type" => "table", "data" => [ row.call("Capital gains tax", "€9.00"), row.call("Solidarity surcharge", "€0.49"), row.call("Church tax", "€0.85"), row.call("Tax", "€10.34") ] },
        { "type" => "table", "data" => [ row.call("Fee", "Free") ] }
      ]
    }
    detail = @client.send(:normalize_event_detail, raw, item: item)

    assert_equal "12.34", detail["amount"]
    assert_equal "12.34", detail["taxes"]
    assert_nil detail["price"]
  end

  test "maps credit card top-ups and stock bonuses" do
    categories = Provider::TradeRepublicClient::EVENT_TYPE_CATEGORIES
    assert_equal "PAYMENT_RECEIVED", categories["PAYMENT_INBOUND_CREDIT_CARD"]
    assert_equal "POC_CREATED", categories["ACQUISITION_TRADE_PERK"]

    %w[PAYMENT_INBOUND_CREDIT_CARD ACQUISITION_TRADE_PERK].each do |event_type|
      assert_equal :financial, Provider::TradeRepublicTimelineEvent.classify("eventType" => event_type), event_type
    end
    assert Provider::TradeRepublicClient.requires_trade_detail?("eventType" => "ACQUISITION_TRADE_PERK")
  end

  test "normalize_event_detail names a stock bonus after its asset" do
    detail = @client.send(:normalize_event_detail, stock_bonus_detail,
      item: { "title" => "Stock Bonus", "subtitle" => "Redeemed", "eventType" => "ACQUISITION_TRADE_PERK" })

    assert_equal "US0231351067", detail["isin"]
    assert_equal "Amazon.com", detail["name"]
    assert_equal "0.055", detail["quantity"]
    assert_equal "10.04", detail["amount"]
  end

  test "stamp duty cancellations are not treated as declined events" do
    cancellation = {
      "eventType" => "STAMP_DUTY_TAX_PAID",
      "title" => "Stamp duty (Portfolio)",
      "subtitle" => "Cancellation of stamp duty"
    }

    assert Provider::TradeRepublicTimelineEvent.stamp_duty_cancellation?(cancellation)
    assert_not Provider::TradeRepublicTimelineEvent.lifecycle_blocks_import?(cancellation)
    assert Provider::TradeRepublicTimelineEvent.lifecycle_blocks_import?(cancellation.merge("status" => "CANCELED"))
    assert Provider::TradeRepublicTimelineEvent.lifecycle_blocks_import?(
      "eventType" => "CARD_TRANSACTION", "subtitle" => "Cancelled"
    )
  end

  test "a voided stamp duty charge is blocked, not treated as a cancellation" do
    voided = {
      "eventType" => "STAMP_DUTY_TAX_PAID",
      "title" => "Stamp duty (Portfolio)",
      "subtitle" => "Cancelled"
    }

    assert_not Provider::TradeRepublicTimelineEvent.stamp_duty_cancellation?(voided)
    assert Provider::TradeRepublicTimelineEvent.lifecycle_blocks_import?(voided)
    assert_not Provider::TradeRepublicTimelineEvent.importable?(voided)
  end

  test "a failed badge still blocks a stamp duty cancellation" do
    cancellation = {
      "eventType" => "STAMP_DUTY_TAX_PAID",
      "title" => "Stamp duty (Portfolio)",
      "subtitle" => "Cancellation of stamp duty"
    }

    assert Provider::TradeRepublicTimelineEvent.lifecycle_blocks_import?(cancellation.merge("badge" => "Failed"))
    assert Provider::TradeRepublicTimelineEvent.lifecycle_blocks_import?(cancellation.merge("badge" => "Declined"))
    assert_not Provider::TradeRepublicTimelineEvent.importable?(cancellation.merge("badge" => "Failed"))
  end

  test "ignores tax report corrections and source of wealth checks" do
    %w[TAX_YEAR_END_REPORT_CORRECTED AML_SOURCE_OF_WEALTH_RESPONSE_EXECUTED].each do |event_type|
      assert_equal :ignored, Provider::TradeRepublicTimelineEvent.classify("eventType" => event_type), event_type
    end
  end

  test "ignores Legal documents timeline rows without an event type" do
    assert_equal :ignored, Provider::TradeRepublicTimelineEvent.classify(
      "title" => "Legal documents",
      "subtitle" => "Accepted"
    )
  end

  test "marks a snapshot partial when malformed positions are skipped" do
    @client.expects(:position_price).never

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "stocksAndETFs", "positions" => [
          { "name" => "Missing identity", "netSize" => "2" },
          { "instrumentId" => "US0378331005", "name" => "Missing quantity" }
        ] }
      ]
    })

    assert_empty positions
    assert_equal [
      "malformed portfolio position skipped: missing instrument ID",
      "malformed portfolio position skipped: missing quantity"
    ], warnings
  end

  test "stores a real exchange symbol from the instrument subscription" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      case payload[:type]
      when "instrument"
        {
          "exchanges" => [
            { "slug" => "LSX", "symbolAtExchange" => "BAS", "active" => true },
            { "slug" => "XETR", "symbolAtExchange" => "BAS", "active" => true },
            { "slug" => "TIB", "symbolAtExchange" => "DE000BASF111", "active" => true }
          ]
        }
      when "ticker"
        { "last" => { "price" => "45.12" } }
      else
        {}
      end
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "stocksAndETFs", "positions" => [
          { "instrumentId" => "DE000BASF111", "name" => "BASF", "netSize" => "10" }
        ] }
      ]
    })

    assert_empty warnings
    assert_equal "BAS", positions.first["symbol"]
    assert_equal "XETR", positions.first["exchange_slug"]
    assert_equal "45.12", positions.first["price"]
  end

  test "ignores instrument symbols that only echo the ISIN" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      case payload[:type]
      when "instrument"
        {
          "exchanges" => [
            { "slug" => "TIB", "symbolAtExchange" => "LU3176111881", "active" => true },
            { "slug" => "LSX", "symbolAtExchange" => "LU3176111881", "active" => true }
          ]
        }
      when "ticker"
        { "last" => { "price" => "12.00" } }
      else
        {}
      end
    end

    positions, _warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "stocksAndETFs", "positions" => [
          { "instrumentId" => "LU3176111881", "name" => "ETF", "netSize" => "2" }
        ] }
      ]
    })

    assert_nil positions.first["symbol"]
    assert_nil positions.first["exchange_slug"]
    assert_equal "12.00", positions.first["price"]
  end

  test "keeps a position when the instrument subscription fails" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      if payload[:type] == "instrument"
        raise Provider::TradeRepublicClient::ProviderUnavailable, "instrument unavailable"
      end

      { "last" => { "price" => "99.50" } }
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "stocksAndETFs", "positions" => [
          { "instrumentId" => "US0378331005", "name" => "Apple", "netSize" => "1" }
        ] }
      ]
    })

    assert_empty warnings
    assert_equal "US0378331005", positions.first["isin"]
    assert_equal "99.50", positions.first["price"]
    assert_nil positions.first["symbol"]
  end

  test "rate limits and transient errors from instrument lookups propagate" do
    [ Provider::TradeRepublicClient::RateLimited, Provider::TradeRepublicClient::TransientProviderError ].each do |error_class|
      @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
        payload = (args.first || kwargs).with_indifferent_access
        raise error_class, "slow down" if payload[:type] == "instrument"

        { "last" => { "price" => "99.50" } }
      end

      assert_raises(error_class) do
        @client.send(:normalize_positions, Object.new, {
          "categories" => [
            { "categoryType" => "stocksAndETFs", "positions" => [
              { "instrumentId" => "US0378331005", "name" => "Apple", "netSize" => "1" }
            ] }
          ]
        })
      end
    end
  end

  test "reuses stored exchange symbols instead of re-subscribing to the instrument" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      requested << payload[:type]
      payload[:type] == "ticker" ? { "last" => { "price" => "45.12" } } : {}
    end

    positions, = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "stocksAndETFs", "positions" => [
          { "instrumentId" => "DE000BASF111", "name" => "BASF", "netSize" => "10" }
        ] }
      ]
    }, known_instrument_symbols: { "DE000BASF111" => { "symbol" => "BAS", "exchange_slug" => "XETR" } })

    assert_not_includes requested, "instrument"
    assert_equal "BAS", positions.first["symbol"]
    assert_equal "XETR", positions.first["exchange_slug"]
  end

  test "does not value listed positions at cost basis when no quote is available" do
    @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
      raise Provider::TradeRepublicClient::ProviderUnavailable
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "stocksAndETFs", "positions" => [
          { "instrumentId" => "US0378331005", "name" => "Apple", "netSize" => "1", "averageBuyIn" => "150.0" }
        ] }
      ]
    })

    assert_nil positions.first["price"]
    assert_equal [ "price unavailable for US0378331005; position kept without valuation" ], warnings
  end

  test "resolves event type and preserves the signed timeline amount" do
    @client.define_singleton_method(:subscribe) do |_websocket, **_payload|
      {
        "sections" => [
          { "title" => "Overview", "data" => [
            { "title" => "Shares", "detail" => { "text" => "1.5" } },
            { "title" => "Total", "detail" => { "text" => "€100.00" } }
          ] },
          { "title" => "Asset", "data" => [
            { "title" => "Apple", "detail" => { "text" => "Apple" } }
          ] },
          { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "US0378331005" } } } } ] }
        ]
      }
    end

    events, = @client.send(:resolve_details, Object.new, [
      {
        "id" => "evt-1",
        "timestamp" => "2026-08-01T10:00:00Z",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "amount" => { "value" => -100.0, "currency" => "EUR" }
      }
    ], nil, [])

    assert_equal "orderExecution", events.first["category"]
    assert_equal(-100.0, events.first.dig("detail", "signed_amount"))
  end

  test "normalize_event_detail parses Dutch share price and Kosten fees" do
    detail = @client.send(:normalize_event_detail, {
      "sections" => [
        { "title" => "Transactie", "data" => [
          { "title" => "Aandelen", "detail" => { "text" => "2" } },
          { "title" => "Aandelenkoers", "detail" => { "text" => "€511,96" } },
          { "title" => "Kosten", "detail" => { "text" => "€1,00" } },
          { "title" => "Totaal", "detail" => { "text" => "€1.024,92" } }
        ] },
        { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "IE00B5BMR087" } } } } ] }
      ]
    }, item: { "title" => "Core S&P 500 USD (Acc)", "subtitle" => "Kopen" })

    assert_equal "IE00B5BMR087", detail["isin"]
    assert_equal "2.0", detail["quantity"]
    assert_equal "511.96", detail["price"]
    assert_equal "1.0", detail["fees"]
    assert_equal "1024.92", detail["amount"]
  end

  test "normalize_event_detail derives buy share price from total net of fees" do
    detail = @client.send(:normalize_event_detail, {
      "sections" => [
        { "title" => "Overview", "data" => [
          { "title" => "Shares", "detail" => { "text" => "2" } },
          { "title" => "Fee", "detail" => { "text" => "€1.00" } },
          { "title" => "Total", "detail" => { "text" => "€1,024.92" } }
        ] },
        { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "IE00B5BMR087" } } } } ] }
      ]
    }, item: { "title" => "Core S&P 500", "subtitle" => "Buy" })

    assert_equal "511.96", detail["price"]
    assert_nil detail["price_source"]
    assert_equal "1.0", detail["fees"]
  end

  test "normalize_event_detail derives sell share price from proceeds plus fees and taxes" do
    detail = @client.send(:normalize_event_detail, {
      "sections" => [
        { "title" => "Overview", "data" => [
          { "title" => "Shares", "detail" => { "text" => "2" } },
          { "title" => "Fee", "detail" => { "text" => "€1.00" } },
          { "title" => "Tax", "detail" => { "text" => "€0.50" } },
          { "title" => "Total", "detail" => { "text" => "€1,022.42" } }
        ] },
        { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "IE00B5BMR087" } } } } ] }
      ]
    }, item: { "title" => "Core S&P 500", "subtitle" => "Sell" })

    # Sell cash = gross - fee - tax → 1022.42 = 2*511.96 - 1 - 0.50
    assert_equal "-2.0", detail["quantity"]
    assert_equal "511.96", detail["price"]
    assert_equal "1.0", detail["fees"]
    assert_equal "0.5", detail["taxes"]
  end

  test "normalize_event_detail reads the exact share price from the Transaction row" do
    detail = @client.send(:normalize_event_detail, {
      "sections" => [
        { "title" => "Overview", "data" => [
          {
            "title" => "Transaction",
            "detail" => { "text" => "1.25 ×  €8.123", "displayValue" => { "text" => "€8.123", "prefix" => "1.25 × " } }
          },
          { "title" => "Total", "detail" => { "text" => "€10.15" } }
        ] }
      ]
    }, item: { "title" => "Core MSCI World", "subtitle" => "Savings plan executed" })

    # The total is rounded to the cent: 10.15 / 1.25 would give 8.12.
    assert_equal "1.25", detail["quantity"]
    assert_equal "8.123", detail["price"]
    assert_equal "detail", detail["price_source"]
    assert_equal "10.15", detail["amount"]
  end

  test "normalize_event_detail reads a Saveback price from the Transaction text" do
    detail = @client.send(:normalize_event_detail, {
      "sections" => [
        { "title" => "Overview", "data" => [
          { "title" => "Transaction", "detail" => { "text" => "0.05 x  €130.32" } },
          { "title" => "Total", "detail" => { "text" => "+ €6.52" } }
        ] }
      ]
    }, item: { "title" => "Core MSCI World", "subtitle" => "Saveback" })

    assert_equal "0.05", detail["quantity"]
    assert_equal "130.32", detail["price"]
  end

  test "normalize_event_detail does not read a percent quote as a share price" do
    [
      { "text" => "500 × 92.67 %" },
      { "text" => "500 × 92.67 %", "displayValue" => { "text" => "92.67", "prefix" => "500 ×" } }
    ].each do |row_detail|
      detail = @client.send(:normalize_event_detail, {
        "sections" => [
          { "title" => "Overview", "data" => [
            { "title" => "Transaction", "detail" => row_detail },
            { "title" => "Total", "detail" => { "text" => "€463.35" } }
          ] }
        ]
      }, item: { "title" => "Italy 3.1% Mar 2040", "subtitle" => "Buy" })

      # The quote is skipped and the price falls back to total ÷ nominal, per
      # unit of nominal like a bond's quotation.
      assert_equal "500.0", detail["quantity"], row_detail.inspect
      assert_equal "0.9267", detail["price"], row_detail.inspect
      assert_nil detail["price_source"], row_detail.inspect
    end
  end

  test "trade_detail_needs_price_backfill detects complete trades without a price read from the detail" do
    trade = ->(detail) { { "category" => "orderExecution", "eventType" => "TRADING_TRADE_EXECUTED", "detail" => detail } }

    assert Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(
      trade.call("isin" => "IE00B5BMR087", "quantity" => "2", "amount" => "1024.92")
    )
    # Derived from the rounded total, or stored before the price rows were read.
    assert Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(
      trade.call("isin" => "IE00B5BMR087", "quantity" => "0.055", "price" => "182.54545454545454545454545454545")
    )
    refute Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(
      trade.call("isin" => "IE00B5BMR087", "quantity" => "2", "price" => "511.96", "price_source" => "detail")
    )
  end

  test "price backfill replaces a derived price with the Transaction row price" do
    event = {
      "id" => "trade-1",
      "timestamp" => 200.days.ago.iso8601,
      "category" => "orderExecution",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "detail" => { "isin" => "US0378331005", "quantity" => "0.0428", "amount" => "10.11", "price" => "236.21495327102803738317757009346" }
    }
    @client.define_singleton_method(:subscribe) do |_websocket, **_payload|
      { "sections" => [
        { "title" => "Overview", "data" => [
          {
            "title" => "Transaction",
            "detail" => { "text" => "0.0428 × € 236.15", "displayValue" => { "text" => "€ 236.15", "prefix" => "0.0428 ×" } }
          },
          { "title" => "Total", "detail" => { "text" => "€ 10.11" } }
        ] },
        { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "US0378331005" } } } } ] }
      ] }
    end

    events, _warnings, backfill_count = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ event ])

    stored = events.find { |candidate| candidate["id"] == "trade-1" }
    assert_equal 1, backfill_count
    assert_equal "236.15", stored.dig("detail", "price")
    assert_equal "detail", stored.dig("detail", "price_source")
    refute Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(stored)
  end

  test "price backfill fetches an old derived price only once when the detail has no price row" do
    event = {
      "id" => "trade-1",
      "timestamp" => 200.days.ago.iso8601,
      "category" => "orderExecution",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "detail" => { "isin" => "IE00B5BMR087", "quantity" => "2", "amount" => "1024.92", "price" => "512.46" }
    }
    @client.define_singleton_method(:subscribe) do |_websocket, **_payload|
      { "sections" => [
        { "title" => "Overview", "data" => [
          { "title" => "Shares", "detail" => { "text" => "2" } },
          { "title" => "Total", "detail" => { "text" => "€1,024.92" } }
        ] }
      ] }
    end

    events, _warnings, backfill_count = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ event ])

    stored = events.find { |candidate| candidate["id"] == "trade-1" }
    assert_equal 0, backfill_count
    assert stored.dig("detail", Provider::TradeRepublicClient::PRICE_BACKFILL_ATTEMPTED_AT_KEY).present?
    refute Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(stored, 2.days.from_now)
  end

  test "price backfill retries an unfixable trade at most once per day" do
    event = {
      "id" => "trade-1",
      "timestamp" => 2.days.ago.iso8601,
      "category" => "orderExecution",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "detail" => { "isin" => "IE00B5BMR087", "quantity" => "2" }
    }
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      { "sections" => [] }
    end

    events, _warnings, backfill_count = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ event ])

    assert_equal [ "trade-1" ], requested
    assert_equal 0, backfill_count
    stored = events.find { |candidate| candidate["id"] == "trade-1" }
    assert stored.dig("detail", Provider::TradeRepublicClient::PRICE_BACKFILL_ATTEMPTED_AT_KEY).present?
    refute Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(stored)
    refute Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(stored, 23.hours.from_now)
    assert Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(stored, 25.hours.from_now)
  end

  test "detail backfill marks a stored trade that stays incomplete" do
    freeze_time
    event = {
      "id" => "trade-1",
      "timestamp" => 2.days.ago.iso8601,
      "category" => "orderExecution",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "detail" => { "amount" => -100.0, "currency" => "EUR" }
    }
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| { "sections" => [] } }

    events, = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ event ])

    stored = events.find { |candidate| candidate["id"] == "trade-1" }
    assert_equal Time.current.iso8601, stored.dig("detail", Provider::TradeRepublicClient::DETAIL_BACKFILL_ATTEMPTED_AT_KEY)
  end

  test "detail backfill leaves no attempt marker on a trade it completes" do
    event = {
      "id" => "trade-1",
      "timestamp" => 2.days.ago.iso8601,
      "category" => "orderExecution",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "detail" => { "amount" => -1024.92, "currency" => "EUR" }
    }
    @client.define_singleton_method(:subscribe) do |_websocket, **_payload|
      { "sections" => [
        { "title" => "Overview", "type" => "table", "data" => [
          { "title" => "Shares", "detail" => { "text" => "2" } },
          { "title" => "Share price", "detail" => { "text" => "€511.96" } },
          { "title" => "Total", "detail" => { "text" => "€1,024.92" } }
        ] },
        { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "IE00B5BMR087" } } } } ] }
      ] }
    end

    events, = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ event ])

    stored = events.find { |candidate| candidate["id"] == "trade-1" }
    assert Provider::TradeRepublicClient.trade_detail_complete?(stored)
    assert_nil stored.dig("detail", Provider::TradeRepublicClient::DETAIL_BACKFILL_ATTEMPTED_AT_KEY)
  end

  test "price backfill stops retrying once the trade is older than the retry window" do
    trade = {
      "category" => "orderExecution",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "timestamp" => 40.days.ago.iso8601,
      "detail" => { "isin" => "IE00B5BMR087", "quantity" => "2" }
    }
    attempted = trade.merge("detail" => trade["detail"].merge(
      Provider::TradeRepublicClient::PRICE_BACKFILL_ATTEMPTED_AT_KEY => 2.days.ago.iso8601
    ))

    assert Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(trade)
    refute Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(attempted)
    assert Provider::TradeRepublicClient.trade_detail_needs_price_backfill?(
      attempted.merge("timestamp" => 29.days.ago.iso8601)
    )
  end

  test "symbol lookups retry daily until the window after the first attempt" do
    key = Provider::TradeRepublicClient::SYMBOL_LOOKUP_ATTEMPTED_AT_KEY
    first_key = Provider::TradeRepublicClient::SYMBOL_LOOKUP_FIRST_ATTEMPTED_AT_KEY
    event = ->(last, first) { { "detail" => { "isin" => "CA60255C8850", key => last&.iso8601, first_key => first&.iso8601 }.compact } }

    assert Provider::TradeRepublicClient.symbol_lookup_due?(event.call(nil, nil))
    refute Provider::TradeRepublicClient.symbol_lookup_due?(event.call(2.hours.ago, 5.days.ago))
    assert Provider::TradeRepublicClient.symbol_lookup_due?(event.call(25.hours.ago, 5.days.ago))
    refute Provider::TradeRepublicClient.symbol_lookup_due?(event.call(25.hours.ago, 31.days.ago))
  end

  test "enrich_trade_instrument_symbols reports ISINs without a usable symbol" do
    @client.define_singleton_method(:instrument_exchange_symbol) do |_websocket, isin|
      isin == "DE000BASF111" ? { symbol: "BAS", exchange_slug: "XETR" } : { symbol: isin, exchange_slug: "TIB" }
    end
    unresolved = []

    symbols = @client.send(
      :enrich_trade_instrument_symbols, Object.new, [],
      extra_isins: %w[DE000BASF111 CA60255C8850], unresolved: unresolved
    )

    assert_equal({ "symbol" => "BAS", "exchange_slug" => "XETR" }, symbols["DE000BASF111"])
    assert_equal [ "CA60255C8850" ], unresolved
  end

  test "price backfill counts only trades whose price was recovered" do
    event = {
      "id" => "trade-1",
      "category" => "orderExecution",
      "eventType" => "TRADING_TRADE_EXECUTED",
      "detail" => { "isin" => "IE00B5BMR087", "quantity" => "2" }
    }
    @client.define_singleton_method(:subscribe) do |_websocket, **_payload|
      {
        "sections" => [
          { "title" => "Overview", "data" => [
            { "title" => "Shares", "detail" => { "text" => "2" } },
            { "title" => "Share price", "detail" => { "text" => "€511.96" } }
          ] },
          { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "IE00B5BMR087" } } } } ] }
        ]
      }
    end

    events, _warnings, backfill_count = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ event ])

    assert_equal 1, backfill_count
    assert_equal "511.96", events.first.dig("detail", "price")
    assert_nil events.first.dig("detail", Provider::TradeRepublicClient::PRICE_BACKFILL_ATTEMPTED_AT_KEY)
  end

  test "backfilled stored events do not move the list cursor" do
    empty_pass = timeline_pass([], nil)
    @client.define_singleton_method(:collect_timeline_topic) do |_websocket, **_|
      empty_pass
    end
    @client.define_singleton_method(:subscribe) do |_websocket, **_payload|
      {
        "sections" => [
          { "title" => "Overview", "data" => [
            { "title" => "Shares", "detail" => { "text" => "1" } },
            { "title" => "Total", "detail" => { "text" => "€10.00" } }
          ] },
          { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "US0378331005" } } } } ] }
        ]
      }
    end

    timeline = @client.send(
      :collect_all_timeline,
      Object.new,
      known_newest_event_id: "newest-1",
      max_pages: 2,
      enrich_events: [ {
        "id" => "old-1",
        "timestamp" => "2024-06-17T10:00:00Z",
        "category" => "orderExecution",
        "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
        "detail" => { "amount" => -10.0 }
      } ]
    )

    assert_equal [ "old-1" ], timeline.events.map { |event| event["id"] }
    assert_equal 1, timeline.detail_backfill_count
    assert timeline.pagination_complete
    assert_nil timeline.newest_event_id
  end

  test "card events do not consume timeline detail requests but transfers read their note" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload
      { "sections" => [] }
    end

    events, = @client.send(:resolve_details, Object.new, [
      {
        "id" => "card-1",
        "timestamp" => "2026-08-01T10:00:00Z",
        "eventType" => "CARD_TRANSACTION",
        "amount" => { "value" => -12.5, "currency" => "EUR" }
      },
      {
        "id" => "transfer-1",
        "timestamp" => "2026-08-01T11:00:00Z",
        "eventType" => "PAYMENT_INBOUND",
        "amount" => { "value" => 50.0, "currency" => "EUR" }
      }
    ], nil, [])

    assert_equal [ { type: "timelineDetailV2", id: "transfer-1" } ], requested
    assert_equal [ "card-1", "transfer-1" ], events.map { |event| event["id"] }
    assert_equal(-12.5, events.first.dig("detail", "signed_amount"))
    assert_nil events.first.dig("detail", Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY)
  end

  test "a transfer detail with a note section stores the note and keeps the timeline amount" do
    freeze_time
    helper = self
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| helper.send(:transfer_detail, note: "Invoice 2026-0001") }

    events, = @client.send(:resolve_details, Object.new, [ transfer_item ], nil, [])

    detail = events.first["detail"]
    assert_equal "Invoice 2026-0001", detail["note"]
    assert_equal Time.current.iso8601, detail[Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY]
    assert_equal 50.0, detail["amount"]
    assert_equal 50.0, detail["signed_amount"]
    assert_nil detail["isin"]
    assert_nil detail["quantity"]
  end

  test "a transfer detail without a note section is marked as read" do
    freeze_time
    helper = self
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| helper.send(:transfer_detail, note: nil) }

    events, = @client.send(:resolve_details, Object.new, [ transfer_item ], nil, [])

    detail = events.first["detail"]
    assert_not detail.key?("note")
    assert_equal Time.current.iso8601, detail[Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY]
  end

  test "the note is read from the note section only" do
    raw = transfer_detail(note: nil)
    raw["sections"] << { "title" => "Reference", "data" => [ { "title" => "Reference", "detail" => { "text" => "from a table" } } ] }
    raw["sections"] << { "type" => "steps", "title" => "Status", "data" => { "text" => "from steps" } }
    raw["sections"] << { "type" => "header", "data" => { "text" => "from header" } }
    raw["sections"] << { "type" => "note", "data" => [ { "text" => "from a table-shaped note" } ] }

    assert_nil @client.send(:normalize_event_detail, raw, item: transfer_item)

    raw["sections"].insert(2, { "type" => "note", "data" => { "text" => "  Invoice 2026-0001  " } })

    assert_equal "Invoice 2026-0001", @client.send(:normalize_event_detail, raw, item: transfer_item)["note"]
  end

  test "a blank note is ignored" do
    assert_nil @client.send(:normalize_event_detail, transfer_detail(note: "   "), item: transfer_item)
  end

  test "stored transfers without a read note are fetched from the backlog" do
    requested = []
    helper = self
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      helper.send(:transfer_detail, note: "Invoice 2026-0001")
    end
    unread = transfer_item(id: "transfer-old").merge("detail" => { "amount" => 50.0, "currency" => "EUR" })
    read = transfer_item(id: "transfer-read").merge(
      "detail" => {
        "amount" => 50.0,
        Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY => "2026-08-02T10:00:00Z",
        Provider::TradeRepublicClient::COUNTERPARTY_CHECKED_AT_KEY => "2026-08-02T10:00:00Z"
      }
    )

    enriched, _warnings, improved = @client.send(
      :enrich_timeline_details, Object.new, [], enrich_events: [ unread, read ], reference_ibans: Set["DE00999999999999999999"]
    )

    assert_equal [ "transfer-old" ], requested
    assert_equal 1, improved
    assert_equal "Invoice 2026-0001", enriched.find { |event| event["id"] == "transfer-old" }.dig("detail", "note")
  end

  test "transfers repeated on a catch-up page are not fetched again once their note was read" do
    requested = []
    helper = self
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      helper.send(:transfer_detail, note: nil)
    end
    page = [ transfer_item(id: "transfer-read"), transfer_item(id: "transfer-new") ]
    events = page.map { |item| @client.send(:build_skeleton_event, item, warnings: []) }

    enriched, = @client.send(:enrich_timeline_details, Object.new, events, note_read_event_ids: [ "transfer-read" ])

    assert_equal [ "transfer-new" ], requested
    assert_equal %w[transfer-read transfer-new], enriched.map { |event| event["id"] }
  end

  test "a failed note fetch is marked as attempted and stays pending" do
    freeze_time
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| raise Provider::TradeRepublicClient::MalformedResponse, "bad detail" }
    stored = transfer_item.merge("detail" => { "amount" => 50.0 })

    enriched, warnings, improved = @client.send(
      :enrich_timeline_details, Object.new, [], enrich_events: [ stored ], reference_ibans: Set["DE00999999999999999999"]
    )

    event = enriched.find { |candidate| candidate["id"] == "transfer-1" }
    assert_equal 0, improved
    assert_equal [ "detail fetch failed for event transfer-1" ], warnings
    assert_equal Time.current.iso8601, event.dig("detail", Provider::TradeRepublicClient::DETAIL_BACKFILL_ATTEMPTED_AT_KEY)
    assert Provider::TradeRepublicClient.cash_note_pending?(event)
  end

  test "transfers waiting for their note come last in the backlog order" do
    note_only = transfer_item(id: "transfer-old").merge("timestamp" => "2020-01-01T10:00:00Z")
    dividend = {
      "id" => "dividend-1", "timestamp" => "2026-08-01T10:00:00Z", "eventType" => "SSP_CORPORATE_ACTION_CASH",
      "category" => "DIVIDEND", "status" => "EXECUTED", "detail" => { "amount" => 4.3 }
    }

    counterparty_only = transfer_item(id: "transfer-note-read").merge(
      "timestamp" => "2019-01-01T10:00:00Z", "detail" => { Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY => "2019-01-02T10:00:00Z" }
    )

    ordered = [ counterparty_only, note_only, dividend ].sort_by { |event| Provider::TradeRepublicClient.detail_backfill_sort_key(event) }

    assert_equal %w[dividend-1 transfer-old transfer-note-read], ordered.map { |event| event["id"] }
  end

  test "only transfers and direct debits are checked for a note" do
    assert Provider::TradeRepublicClient.cash_note_pending?(transfer_item(event_type: "BANK_TRANSACTION_OUTGOING_DIRECT_DEBIT"))
    assert_not Provider::TradeRepublicClient.cash_note_pending?(transfer_item(event_type: "CARD_TRANSACTION"))
    assert_not Provider::TradeRepublicClient.cash_note_pending?(transfer_item(event_type: "INTEREST_PAYOUT"))
    assert_not Provider::TradeRepublicClient.cash_note_pending?(transfer_item.merge("status" => "CANCELED"))
    assert_not Provider::TradeRepublicClient.cash_note_pending?(
      transfer_item.merge("detail" => { "note" => "Invoice 2026-0001", Provider::TradeRepublicClient::COUNTERPARTY_CHECKED_AT_KEY => "2026-08-02T10:00:00Z" })
    )
  end

  test "a transfer read for its note before the counterparty check is read again" do
    assert Provider::TradeRepublicClient.cash_note_pending?(transfer_item.merge("detail" => { "note" => "Invoice 2026-0001" }))
    assert Provider::TradeRepublicClient.cash_note_pending?(
      transfer_item.merge("detail" => { Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY => "2026-08-02T10:00:00Z" })
    )
    assert_not Provider::TradeRepublicClient.cash_note_read?(transfer_item.merge("detail" => { "note" => "Invoice 2026-0001" }))
  end

  test "reference IBANs come from every reference account field, normalized, without the Cash account's own IBAN" do
    account = {
      "securitiesAccountNumber" => "0000000000",
      "cashAccount" => { "iban" => "DE00 1111 1111 1111 1111 11", "bic" => "TRBKDEBBXXX" },
      "referenceAccount" => { "iban" => "de00 2222 2222 2222 2222 22", "bic" => nil },
      "referenceAccountV2" => { "iban" => "DE00222222222222222222", "bic" => nil, "bankName" => "Bank", "logoUrl" => nil },
      "referenceAccountList" => [
        { "iban" => "FR00 3333 3333 3333 3333 3333 333", "bic" => nil, "bankName" => "Banque", "logoUrl" => nil },
        { "iban" => "DE00111111111111111111", "bic" => nil, "bankName" => "Trade Republic", "logoUrl" => nil },
        { "iban" => "not an iban" },
        "DE00444444444444444444"
      ]
    }

    assert_equal %w[DE00222222222222222222 FR0033333333333333333333333].to_set,
      Provider::TradeRepublicClient.reference_ibans(account)
    assert_equal Set["DE00222222222222222222"],
      Provider::TradeRepublicClient.reference_ibans({ "referenceAccountList" => { "iban" => "DE00222222222222222222" } })
    assert_empty Provider::TradeRepublicClient.reference_ibans({ "securitiesAccountNumber" => "0000000000" })
    assert_empty Provider::TradeRepublicClient.reference_ibans(nil)
  end

  test "a transfer from a reference account is marked as such and neither IBAN is stored" do
    freeze_time
    helper = self
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| helper.send(:transfer_detail, note: "Savings") }
    own = transfer_item(id: "transfer-own", event_type: "INCOMING_TRANSFER")
    other = transfer_item(id: "transfer-other", event_type: "INCOMING_TRANSFER")
    events = [ own, other ].map { |item| @client.send(:build_skeleton_event, item, warnings: []) }

    # The detail stub names DE00 0000 0000 0000 0000 00 for every transfer.
    enriched, = @client.send(:enrich_timeline_details, Object.new, events.first(1), reference_ibans: Set["DE00000000000000000000"])
    unmatched, = @client.send(:enrich_timeline_details, Object.new, events.last(1), reference_ibans: Set["DE00999999999999999999"])

    detail = enriched.sole["detail"]
    assert_equal "reference_account", detail[Provider::TradeRepublicClient::COUNTERPARTY_KEY]
    assert_equal "Savings", detail["note"]
    assert_equal Time.current.iso8601, detail[Provider::TradeRepublicClient::COUNTERPARTY_CHECKED_AT_KEY]
    assert_not Provider::TradeRepublicClient.cash_note_pending?(enriched.sole)
    assert_not unmatched.sole["detail"].key?(Provider::TradeRepublicClient::COUNTERPARTY_KEY)
    assert_equal Time.current.iso8601, unmatched.sole.dig("detail", Provider::TradeRepublicClient::COUNTERPARTY_CHECKED_AT_KEY)
    [ enriched.sole, unmatched.sole ].each do |event|
      assert_no_match(/DE00\s?0000|DE00999/, event.to_json)
    end
  end

  test "without reference accounts a transfer's counterparty stays unchecked and the sync warns once" do
    freeze_time
    helper = self
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| helper.send(:transfer_detail, note: "Savings") }
    events = %w[transfer-a transfer-b].map { |id| @client.send(:build_skeleton_event, transfer_item(id: id), warnings: []) }

    enriched, warnings, = @client.send(:enrich_timeline_details, Object.new, events, reference_ibans: Set.new)

    assert_equal [ Provider::TradeRepublicClient::NO_REFERENCE_ACCOUNTS_WARNING ], warnings
    enriched.each do |event|
      assert_equal Time.current.iso8601, event.dig("detail", Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY)
      assert_equal "Savings", event.dig("detail", "note")
      assert_not event["detail"].key?(Provider::TradeRepublicClient::COUNTERPARTY_CHECKED_AT_KEY)
      assert_not event["detail"].key?(Provider::TradeRepublicClient::COUNTERPARTY_KEY)
      assert Provider::TradeRepublicClient.cash_note_pending?(event)
    end

    _, warnings_with_reference, = @client.send(:enrich_timeline_details, Object.new, events, reference_ibans: Set["DE00999999999999999999"])
    assert_empty warnings_with_reference
  end

  test "a transfer read only for its note waits for the counterparty check until a sync lists a reference account" do
    note_only = transfer_item(id: "transfer-note-only").merge(
      "detail" => { "amount" => 50.0, "note" => "Savings", Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY => "2026-08-02T10:00:00Z" }
    )
    assert_not Provider::TradeRepublicClient.cash_note_pending?(note_only, check_counterparty: false)
    assert Provider::TradeRepublicClient.cash_note_pending?(note_only, check_counterparty: true)
    assert Provider::TradeRepublicClient.cash_note_read?(note_only, check_counterparty: false)
    assert_not Provider::TradeRepublicClient.cash_note_read?(note_only, check_counterparty: true)

    requested = []
    helper = self
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      helper.send(:transfer_detail, note: "Savings")
    end

    enriched, warnings, improved = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ note_only ], reference_ibans: Set.new)

    assert_empty requested
    assert_equal 0, improved
    assert_equal [ Provider::TradeRepublicClient::NO_REFERENCE_ACCOUNTS_WARNING ], warnings
    assert_empty enriched

    enriched, warnings, improved = @client.send(
      :enrich_timeline_details, Object.new, [], enrich_events: [ note_only ], reference_ibans: Set["DE00000000000000000000"]
    )

    assert_equal [ "transfer-note-only" ], requested
    assert_equal 1, improved
    assert_empty warnings
    assert_equal "reference_account", enriched.sole.dig("detail", Provider::TradeRepublicClient::COUNTERPARTY_KEY)
  end

  test "a transfer on a catch-up page whose note was read is checked from its stored copy only when a reference account is listed" do
    requested = []
    helper = self
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      helper.send(:transfer_detail, note: "Savings")
    end
    stored = transfer_item(id: "transfer-page").merge(
      "detail" => { "amount" => 50.0, "note" => "Savings", Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY => "2026-08-02T10:00:00Z" }
    )
    page = [ @client.send(:build_skeleton_event, transfer_item(id: "transfer-page"), warnings: []) ]

    @client.send(:enrich_timeline_details, Object.new, page, enrich_events: [ stored ], note_read_event_ids: [ "transfer-page" ], reference_ibans: Set.new)
    assert_empty requested

    enriched, = @client.send(
      :enrich_timeline_details, Object.new, page, enrich_events: [ stored ], note_read_event_ids: [ "transfer-page" ],
      reference_ibans: Set["DE00000000000000000000"]
    )
    assert_equal [ "transfer-page" ], requested
    assert_equal "reference_account", enriched.sole.dig("detail", Provider::TradeRepublicClient::COUNTERPARTY_KEY)
    assert_equal "Savings", enriched.sole.dig("detail", "note")
  end

  test "a transfer on a catch-up page checked from its stored copy keeps the page's newer status and title" do
    helper = self
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| helper.send(:transfer_detail, note: "Savings") }
    stored = transfer_item(id: "transfer-page", event_type: "OUTGOING_TRANSFER").merge(
      "status" => "PENDING", "subtitle" => "Pending",
      "detail" => { "amount" => 50.0, "note" => "Savings", Provider::TradeRepublicClient::NOTE_CHECKED_AT_KEY => "2026-08-02T10:00:00Z" }
    )
    fresh = transfer_item(id: "transfer-page", event_type: "OUTGOING_TRANSFER").merge("status" => "EXECUTED", "subtitle" => "Sent", "title" => "Renamed")
    page = [ @client.send(:build_skeleton_event, fresh, warnings: []) ]

    enriched, = @client.send(
      :enrich_timeline_details, Object.new, page, enrich_events: [ stored ], note_read_event_ids: [ "transfer-page" ],
      reference_ibans: Set["DE00000000000000000000"]
    )

    event = enriched.sole
    assert_equal [ "EXECUTED", "Sent", "Renamed" ], event.values_at("status", "subtitle", "title")
    assert_equal "reference_account", event.dig("detail", Provider::TradeRepublicClient::COUNTERPARTY_KEY)
    assert_equal "Savings", event.dig("detail", "note")
    assert event.dig("detail", Provider::TradeRepublicClient::COUNTERPARTY_CHECKED_AT_KEY).present?

    # Once the page shows it cancelled, its stored copy is not read for the check.
    requested = []
    @client.define_singleton_method(:subscribe) { |_websocket, **payload| requested << payload[:id] }
    cancelled = [ @client.send(:build_skeleton_event, fresh.merge("status" => "CANCELED"), warnings: []) ]
    enriched, = @client.send(
      :enrich_timeline_details, Object.new, cancelled, enrich_events: [ stored ], note_read_event_ids: [ "transfer-page" ],
      reference_ibans: Set["DE00000000000000000000"]
    )
    assert_empty requested
    assert_equal "CANCELED", enriched.sole["status"]
  end

  test "no warning when the only transfers are already checked ones on the catch-up page" do
    page = [ @client.send(:build_skeleton_event, transfer_item(id: "transfer-checked"), warnings: []) ]
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| raise "no detail should be read" }

    _, warnings, = @client.send(:enrich_timeline_details, Object.new, page, note_read_event_ids: [ "transfer-checked" ], reference_ibans: Set.new)

    assert_empty warnings
  end

  test "a direct debit from the reference account is marked as one" do
    helper = self
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| helper.send(:transfer_detail, note: nil) }
    debit = @client.send(:build_skeleton_event, transfer_item(id: "debit-1", event_type: "PAYMENT_INBOUND_SEPA_DIRECT_DEBIT"), warnings: [])

    enriched, = @client.send(:enrich_timeline_details, Object.new, [ debit ], reference_ibans: Set["DE00000000000000000000"])

    assert_equal "reference_account", enriched.sole.dig("detail", Provider::TradeRepublicClient::COUNTERPARTY_KEY)
  end

  test "an IBAN row whose detail is not a hash is skipped" do
    raw = transfer_detail(note: nil)
    raw["sections"] << { "title" => "Recipient", "type" => "table", "data" => [
      { "title" => "IBAN", "detail" => "DE00 5555 5555 5555 5555 55" },
      { "title" => "IBAN", "detail" => nil }
    ] }

    assert @client.send(:reference_account_counterparty?, raw, Set["DE00000000000000000000"])
  end

  test "IBANs with non-breaking or other unicode spaces are normalized" do
    nbsp = "\u00A0"
    assert_equal "DE00000000000000000000", Provider::TradeRepublicClient.normalize_iban("DE00#{nbsp}0000#{nbsp}0000\u2009 0000 0000 00")
    assert_equal Set["DE00222222222222222222"],
      Provider::TradeRepublicClient.reference_ibans({ "referenceAccountList" => [ { "iban" => "DE00#{nbsp}2222#{nbsp}2222#{nbsp}2222#{nbsp}2222#{nbsp}22" } ] })

    raw = transfer_detail(note: nil)
    raw["sections"].find { |section| section["title"] == "Overview" }["data"].last["detail"]["text"] = "DE00#{nbsp}0000#{nbsp}0000#{nbsp}0000#{nbsp}0000#{nbsp}00"
    assert @client.send(:reference_account_counterparty?, raw, Set["DE00000000000000000000"])
  end

  test "a transfer is not matched without reference accounts or with more than one IBAN in its detail" do
    raw = transfer_detail(note: nil)
    reference = Set["DE00000000000000000000"]

    assert @client.send(:reference_account_counterparty?, raw, reference)
    assert_not @client.send(:reference_account_counterparty?, raw, Set.new)

    # The legacy layout names the other party in the overview ("From"/"Von");
    # a second, different IBAN anywhere makes the detail ambiguous.
    raw["sections"] << { "title" => "Recipient", "type" => "table", "data" => [
      { "title" => "IBAN", "detail" => { "text" => "DE00 5555 5555 5555 5555 55", "type" => "text" } }
    ] }
    assert_not @client.send(:reference_account_counterparty?, raw, reference)

    # The same IBAN twice, and an empty IBAN row, still match.
    raw["sections"].last["data"] = [
      { "title" => "IBAN", "detail" => { "text" => "DE00000000000000000000", "type" => "text" } },
      { "title" => "IBAN", "detail" => { "text" => "", "type" => "text" } }
    ]
    assert @client.send(:reference_account_counterparty?, raw, reference)
  end

  test "new dividends fetch details without changing the timeline amount" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      {
        "sections" => [
          { "title" => "You received €4.30", "type" => "header", "data" => {
            "icon" => { "asset" => "logos/US0378331005/v2", "badge" => nil }
          } },
          { "title" => "Transaction", "data" => [
            { "title" => "Shares", "detail" => { "text" => "10.000000" } },
            { "title" => "Dividend per share", "detail" => { "text" => "0,51 €" } },
            { "title" => "Tax", "detail" => { "text" => "0,80 €" } },
            { "title" => "Total", "detail" => { "text" => "4,25 €" } }
          ] },
          { "title" => "Documents", "data" => [ { "title" => "Documents", "detail" => "01.08.2026" } ] }
        ]
      }
    end

    events, = @client.send(:resolve_details, Object.new, [
      {
        "id" => "dividend-1",
        "timestamp" => "2026-08-01T10:00:00Z",
        "title" => "Apple",
        "eventType" => "CREDIT",
        "category" => "DIVIDEND",
        "amount" => { "value" => 4.3, "currency" => "EUR" }
      }
    ], nil, [])

    detail = events.first["detail"]
    assert_equal [ "dividend-1" ], requested
    assert_equal "US0378331005", detail["isin"]
    assert_equal "10.0", detail["quantity"]
    assert_equal "0.51", detail["dividend_per_share"]
    assert_equal "0.8", detail["taxes"]
    assert_equal 4.3, detail["amount"]
    assert_nil detail["price"]
  end

  test "dividends that already have details are not fetched again" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      { "sections" => [] }
    end
    stored = {
      "id" => "dividend-1",
      "timestamp" => "2026-08-01T10:00:00Z",
      "category" => "DIVIDEND",
      "detail" => { "isin" => "US0378331005", "amount" => 4.3 }
    }

    @client.send(:enrich_timeline_details, Object.new, [ stored ], enrich_events: [ stored.merge("detail" => nil) ])

    assert_empty requested
  end

  test "stored dividends without details are fetched from the backlog" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      {
        "sections" => [
          { "title" => "You received €4.30", "type" => "header", "data" => {
            "icon" => { "asset" => "logos/US0378331005/v2", "badge" => nil }
          } },
          { "title" => "Transaction", "data" => [ { "title" => "Shares", "detail" => { "text" => "10.000000" } } ] }
        ]
      }
    end
    stored = {
      "id" => "dividend-1",
      "timestamp" => "2024-12-27T10:00:00Z",
      "eventType" => "SSP_CORPORATE_ACTION_CASH",
      "category" => "DIVIDEND",
      "status" => "EXECUTED",
      "detail" => { "amount" => 4.3, "currency" => "EUR" }
    }

    enriched, = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ stored ])

    assert_equal [ "dividend-1" ], requested
    assert_equal "US0378331005", enriched.find { |event| event["id"] == "dividend-1" }.dig("detail", "isin")
  end

  test "detail backfill marks a stored dividend that stays without details" do
    freeze_time
    stored = {
      "id" => "dividend-1",
      "timestamp" => "2024-12-27T10:00:00Z",
      "eventType" => "SSP_CORPORATE_ACTION_CASH",
      "category" => "DIVIDEND",
      "status" => "EXECUTED",
      "detail" => { "amount" => 4.3, "currency" => "EUR" }
    }
    @client.define_singleton_method(:subscribe) { |_websocket, **_payload| { "sections" => [] } }

    enriched, = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: [ stored ])

    dividend = enriched.find { |event| event["id"] == "dividend-1" }
    assert_equal Time.current.iso8601, dividend.dig("detail", Provider::TradeRepublicClient::DETAIL_BACKFILL_ATTEMPTED_AT_KEY)
  end

  test "trade savings saveback and round-up events request timeline details" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      {
        "sections" => [
          { "title" => "Overview", "data" => [
            { "title" => "Shares", "detail" => { "text" => "1.5" } },
            { "title" => "Total", "detail" => { "text" => "€100.00" } }
          ] },
          { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "US0378331005" } } } } ] }
        ]
      }
    end

    items = [
      { "id" => "trade-1", "eventType" => "TRADING_TRADE_EXECUTED", "amount" => { "value" => -100.0 } },
      { "id" => "savings-1", "eventType" => "SAVINGS_PLAN_INVOICE_CREATED", "amount" => { "value" => -25.0 } },
      { "id" => "saveback-1", "eventType" => "SAVEBACK_AGGREGATE", "amount" => { "value" => -3.74 } },
      { "id" => "roundup-1", "eventType" => "SPARE_CHANGE_AGGREGATE", "amount" => { "value" => -0.40 } }
    ]

    events, = @client.send(:resolve_details, Object.new, items, nil, [])

    assert_equal %w[trade-1 savings-1 saveback-1 roundup-1], requested
    assert events.all? { |event| event.dig("detail", "isin") == "US0378331005" }
  end

  test "mixed pages prioritize reserved new details then backlog within the shared cap" do
    requested = []
    detail_response = {
      "sections" => [
        { "title" => "Overview", "data" => [
          { "title" => "Shares", "detail" => { "text" => "1" } },
          { "title" => "Total", "detail" => { "text" => "€10.00" } }
        ] },
        { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "US0378331005" } } } } ] }
      ]
    }
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      detail_response
    end

    new_events = (Provider::TradeRepublicClient::MAX_TIMELINE_DETAILS_DELTA_RESERVED + 5).times.map do |index|
      {
        "id" => "new-#{index}",
        "timestamp" => "2026-09-0#{index % 9 + 1}T10:00:00Z",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "category" => "orderExecution",
        "detail" => { "amount" => -10.0 }
      }
    end
    backlog = 10.times.map do |index|
      {
        "id" => "old-#{index}",
        "timestamp" => "2025-01-0#{index % 9 + 1}T10:00:00Z",
        "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
        "category" => "orderExecution",
        "detail" => { "amount" => -10.0 }
      }
    end

    events, warnings, backfill_count = @client.send(
      :enrich_timeline_details,
      Object.new,
      new_events,
      enrich_events: backlog
    )

    reserved = Provider::TradeRepublicClient::MAX_TIMELINE_DETAILS_DELTA_RESERVED
    assert_equal reserved.times.map { |index| "new-#{index}" } + backlog.map { |event| event["id"] } +
      (reserved...new_events.size).map { |index| "new-#{index}" }, requested
    assert_equal backlog.size, backfill_count
    assert_empty warnings
    assert events.any? { |event| event["id"] == "old-0" && event.dig("detail", "isin") == "US0378331005" }
  end

  test "failed detail attempts consume budget without blocking later candidates" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload[:id]
      raise Provider::TradeRepublicClient::MalformedResponse, "bad" if payload[:id] == "fail-1"

      {
        "sections" => [
          { "title" => "Overview", "data" => [
            { "title" => "Shares", "detail" => { "text" => "1" } },
            { "title" => "Total", "detail" => { "text" => "€10.00" } }
          ] },
          { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "US0378331005" } } } } ] }
        ]
      }
    end

    events, warnings, = @client.send(
      :enrich_timeline_details,
      Object.new,
      [
        { "id" => "fail-1", "eventType" => "TRADING_TRADE_EXECUTED", "category" => "orderExecution", "detail" => { "amount" => -1 } },
        { "id" => "ok-1", "eventType" => "TRADING_TRADE_EXECUTED", "category" => "orderExecution", "detail" => { "amount" => -1 } }
      ],
      enrich_events: []
    )

    assert_equal %w[fail-1 ok-1], requested
    assert_includes warnings, "detail fetch failed for event fail-1"
    assert_nil events.find { |event| event["id"] == "fail-1" }.dig("detail", "isin")
    assert_equal "US0378331005", events.find { |event| event["id"] == "ok-1" }.dig("detail", "isin")
  end

  test "rejects an expired pending login state" do
    pending = {
      "process_id" => "process-1",
      "session_blob" => "session=1",
      "expires_at" => 1.minute.ago.iso8601
    }
    encoded = Base64.strict_encode64(JSON.generate(pending))

    assert_raises(Provider::TradeRepublicClient::LoginExpired) do
      @client.send(:decode_pending, encoded)
    end
  end

  test "does not collapse distinct timeline events that have no id" do
    responses = {
      "timelineTransactions" => timeline_pass([
        { "timestamp" => "2026-08-02T10:00:00Z", "eventType" => "CARD_TRANSACTION" },
        { "timestamp" => "2026-08-02T11:00:00Z", "eventType" => "CARD_TRANSACTION" }
      ], nil),
      "timelineActivityLog" => timeline_pass([], nil)
    }
    @client.define_singleton_method(:collect_timeline_topic) do |_websocket, topic:, **_|
      responses.fetch(topic)
    end

    events = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: nil, max_pages: 1).events

    assert_equal 2, events.size
  end

  test "keeps the page containing the cursor as an overlap window" do
    @client.define_singleton_method(:subscribe) do |_websocket, payload|
      if payload[:type] == "timelineTransactions"
        { "items" => [ { "id" => "new", "timestamp" => "2026-08-03" }, { "id" => "old", "timestamp" => "2026-08-02" } ], "cursors" => { "after" => "next-page" } }
      else
        { "items" => [], "cursors" => {} }
      end
    end

    events = @client.send(:collect_all_timeline, Object.new, known_newest_event_id: "old", max_pages: 2).events

    assert_equal %w[new old], events.map { |event| event["id"] }
  end

  test "retries a network timeout with bounded backoff" do
    attempts = 0
    @client.stubs(:sleep_for)
    @client.define_singleton_method(:sync_once) do |**_|
      attempts += 1
      raise Provider::TradeRepublicClient::Timeout, "timeout" if attempts == 1

      :ok
    end

    assert_equal :ok, @client.sync(session_txt: "session")
    assert_equal 2, attempts
  end

  test "uses Retry-After for a bounded rate-limit retry" do
    attempts = 0
    sleeps = []
    @client.define_singleton_method(:sleep_for) { |seconds| sleeps << seconds }
    @client.define_singleton_method(:sync_once) do |**_|
      attempts += 1
      raise Provider::TradeRepublicClient::RateLimited.new("rate limited", retry_after: 1.25) if attempts == 1

      :ok
    end

    assert_equal :ok, @client.sync(session_txt: "session")
    assert_equal [ 1.25 ], sleeps
  end

  test "does not retry expired sessions or malformed payloads" do
    [ Provider::TradeRepublicClient::AuthenticationRequired, Provider::TradeRepublicClient::MalformedResponse ].each do |error_class|
      attempts = 0
      @client.define_singleton_method(:sleep_for) { |_seconds| flunk "unexpected retry" }
      @client.define_singleton_method(:sync_once) do |**_|
        attempts += 1
        raise error_class, "fatal"
      end

      assert_raises(error_class) { @client.sync(session_txt: "session") }
      assert_equal 1, attempts
    end
  end

  test "rejects malformed QR login state" do
    assert_raises(Provider::TradeRepublicClient::InvalidChallenge) do
      @client.send(:decode_qr_pending, "not-base64")
    end
  end

  test "rejects expired QR login state" do
    pending = {
      "challenge_id" => "challenge-1",
      "session_blob" => "session=1",
      "expires_at" => 1.minute.ago.iso8601
    }
    encoded = Base64.strict_encode64(JSON.generate(pending))

    assert_raises(Provider::TradeRepublicClient::LoginExpired) do
      @client.send(:decode_qr_pending, encoded)
    end
  end

  test "classifies an already processed QR token as expired" do
    response = Struct.new(:code, :body).new(
      "409",
      { "errors" => [ { "errorCode" => "ALREADY_PROCESSED" } ] }.to_json
    )

    assert_raises(Provider::TradeRepublicClient::LoginExpired) do
      @client.send(:raise_login_error, response)
    end
  end

  test "enriches stored savings-plan events with targeted timeline details" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested << payload
      {
        "sections" => [
          { "title" => "Overview", "data" => [
            { "title" => "Shares", "detail" => { "text" => "0.25" } },
            { "title" => "Total", "detail" => { "text" => "€25.00" } }
          ] },
          { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "IE00B4L5Y983" } } } } ] }
        ]
      }
    end

    enriched, warnings = @client.send(
      :enrich_timeline_details,
      Object.new,
      [],
      enrich_events: [ {
        "id" => "savings-1",
        "timestamp" => "2026-06-17T10:00:00Z",
        "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
        "title" => "MSCI World",
        "detail" => { "amount" => -25.0, "currency" => "EUR" }
      } ]
    )

    assert_empty warnings
    assert_equal 1, enriched.size
    assert_equal [ { type: "timelineDetailV2", id: "savings-1" } ], requested
    assert_equal "orderExecution", enriched.first["category"]
    assert_equal "IE00B4L5Y983", enriched.first.dig("detail", "isin")
    assert_equal BigDecimal("0.25"), BigDecimal(enriched.first.dig("detail", "quantity").to_s)
  end

  test "caps targeted detail enrichment and leaves leftovers for a later sync" do
    requested_ids = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested_ids << payload[:id]
      {
        "sections" => [
          { "data" => [
            { "title" => "Shares", "detail" => { "text" => "1" } },
            { "detail" => { "action" => { "payload" => { "instrumentId" => "US0378331005" } } } }
          ] }
        ]
      }
    end

    max = Provider::TradeRepublicClient::MAX_TIMELINE_DETAILS
    events = (max + 3).times.map do |index|
      {
        "id" => "savings-#{index}",
        "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
        "detail" => { "amount" => -10.0 }
      }
    end

    enriched, warnings = @client.send(:enrich_timeline_details, Object.new, [], enrich_events: events)

    assert_equal max, enriched.size
    assert_equal max, requested_ids.size
    assert_includes warnings.first, "detail enrichment truncated"
  end

  test "detail enrichment failures become warnings while transient errors still raise" do
    calls = 0
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      calls += 1
      raise Provider::TradeRepublicClient::MalformedResponse, "bad detail" if payload[:id] == "fail-soft"
      raise Provider::TradeRepublicClient::Timeout, "timeout" if payload[:id] == "fail-hard"

      { "sections" => [] }
    end

    enriched, warnings = @client.send(
      :enrich_timeline_details,
      Object.new,
      [],
      enrich_events: [ { "id" => "fail-soft", "eventType" => "SAVINGS_PLAN_INVOICE_CREATED" } ]
    )

    # The failed attempt is recorded, so the backlog moves on to other events.
    assert_equal [ "fail-soft" ], enriched.map { |event| event["id"] }
    assert enriched.first.dig("detail", Provider::TradeRepublicClient::DETAIL_BACKFILL_ATTEMPTED_AT_KEY).present?
    assert_equal [ "detail fetch failed for event fail-soft" ], warnings

    assert_raises(Provider::TradeRepublicClient::Timeout) do
      @client.send(
        :enrich_timeline_details,
        Object.new,
        [],
        enrich_events: [ { "id" => "fail-hard", "eventType" => "SAVINGS_PLAN_INVOICE_CREATED" } ]
      )
    end
  end

  test "merge prefers richer detail fields over a later thin timeline copy" do
    merged = @client.send(
      :merge_enriched_events,
      [ {
        "id" => "savings-1",
        "category" => "orderExecution",
        "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
        "detail" => { "amount" => -25.0, "isin" => "IE00B4L5Y983", "quantity" => "0.25" }
      } ],
      [ {
        "id" => "savings-1",
        "category" => "orderExecution",
        "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
        "detail" => { "amount" => -25.0, "currency" => "EUR" }
      } ]
    )

    assert_equal 1, merged.size
    assert_equal "IE00B4L5Y983", merged.first.dig("detail", "isin")
    assert_equal "0.25", merged.first.dig("detail", "quantity")
    assert_equal "EUR", merged.first.dig("detail", "currency")
  end

  test "normalized events preserve lifecycle status deleted hidden and badge" do
    event = @client.send(
      :build_normalized_event,
      {
        "id" => "card-1",
        "timestamp" => "2026-09-02T10:00:00Z",
        "title" => "Coffee",
        "subtitle" => "Card payment",
        "eventType" => "CARD_TRANSACTION",
        "status" => "EXECUTED",
        "deleted" => false,
        "hidden" => true,
        "badge" => "Executed",
        "amount" => { "value" => -4.5, "currency" => "EUR" }
      },
      category: "POC_CREATED",
      detail: nil
    )

    assert_equal "EXECUTED", event["status"]
    assert_equal false, event["deleted"]
    assert_equal true, event["hidden"]
    assert_equal "Executed", event["badge"]
    assert_equal(-4.5, event.dig("detail", "amount"))
  end

  test "skeleton warnings only fire for truly unknown event types" do
    warnings = []
    @client.send(
      :build_skeleton_event,
      { "id" => "admin-1", "eventType" => "CARD_VERIFICATION", "title" => "Card verification" },
      warnings: warnings
    )
    assert_empty warnings

    @client.send(
      :build_skeleton_event,
      { "id" => "gap-1", "eventType" => "BRAND_NEW_MAPPING_GAP", "title" => "Mystery" },
      warnings: warnings
    )
    assert_equal [ "unsupported timeline event type BRAND_NEW_MAPPING_GAP" ], warnings
  end

  test "declined or deleted trade events are not treated as incomplete detail candidates" do
    declined = {
      "id" => "declined-1",
      "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
      "category" => "orderExecution",
      "status" => "DECLINED",
      "detail" => { "amount" => -25.0 }
    }
    deleted = declined.merge("id" => "deleted-1", "status" => "EXECUTED", "deleted" => true)
    executed = declined.merge("id" => "ok-1", "status" => "EXECUTED", "deleted" => false)

    assert_not Provider::TradeRepublicClient.incomplete_trade_detail_event?(declined)
    assert_not Provider::TradeRepublicClient.incomplete_trade_detail_event?(deleted)
    assert Provider::TradeRepublicClient.incomplete_trade_detail_event?(executed)
  end

  test "detail enrichment skips ignored and non-importable events" do
    requested_ids = []
    @client.define_singleton_method(:subscribe) do |_websocket, **payload|
      requested_ids << payload[:id]
      { "sections" => [] }
    end

    events = [
      { "id" => "admin-1", "eventType" => "CARD_VERIFICATION", "category" => nil },
      {
        "id" => "declined-1",
        "eventType" => "CARD_TRANSACTION",
        "category" => "POC_CREATED",
        "status" => "DECLINED",
        "detail" => { "amount" => -12.0 }
      },
      {
        "id" => "trade-1",
        "eventType" => "SAVINGS_PLAN_INVOICE_CREATED",
        "category" => "orderExecution",
        "detail" => { "amount" => -25.0 }
      }
    ]

    @client.send(:enrich_timeline_details, Object.new, events, enrich_events: [])

    assert_equal [ "trade-1" ], requested_ids
  end

  test "prefer_richer_event keeps newer lifecycle fields including false booleans" do
    previous = {
      "id" => "card-1",
      "category" => "POC_CREATED",
      "status" => "AUTHORIZED",
      "deleted" => true,
      "hidden" => true,
      "detail" => { "amount" => -10.0, "isin" => "US0378331005" }
    }
    incoming = {
      "id" => "card-1",
      "category" => "POC_CREATED",
      "status" => "EXECUTED",
      "deleted" => false,
      "hidden" => false,
      "detail" => { "amount" => -10.0, "currency" => "EUR" }
    }

    merged = @client.send(:prefer_richer_event, previous, incoming)

    assert_equal "EXECUTED", merged["status"]
    assert_equal false, merged["deleted"]
    assert_equal false, merged["hidden"]
    assert_equal "US0378331005", merged.dig("detail", "isin")
    assert_equal "EUR", merged.dig("detail", "currency")
  end

  test "enrich_trade_instrument_symbols stamps sold ISINs missing from portfolio" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      if payload[:type] == "instrument" && payload[:id] == "NL0000303709"
        {
          "exchanges" => [
            { "slug" => "XETR", "symbolAtExchange" => "ABN", "active" => true }
          ]
        }
      else
        {}
      end
    end

    events = [
      {
        "id" => "sell-abn",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "category" => "orderExecution",
        "detail" => {
          "isin" => "NL0000303709",
          "quantity" => "-10",
          "amount" => "150.00",
          "currency" => "EUR"
        }
      }
    ]

    symbols = @client.send(
      :enrich_trade_instrument_symbols,
      Object.new,
      events,
      known_symbols: { "DE000BASF111" => { "symbol" => "BAS", "exchange_slug" => "XETR" } }
    )

    assert_equal "ABN", events.first.dig("detail", "symbol")
    assert_equal "XETR", events.first.dig("detail", "exchange_slug")
    assert_equal "ABN", symbols.dig("NL0000303709", "symbol")
    assert_equal "BAS", symbols.dig("DE000BASF111", "symbol")
  end

  test "enrich_trade_instrument_symbols skips known symbols and respects the lookup cap" do
    looked_up = []
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      if payload[:type] == "instrument"
        looked_up << payload[:id]
        {
          "exchanges" => [
            { "slug" => "XETR", "symbolAtExchange" => "T#{looked_up.size}", "active" => true }
          ]
        }
      else
        {}
      end
    end

    known = { "HELD001" => { "symbol" => "HOLD", "exchange_slug" => "XETR" } }
    events = ([
      {
        "id" => "held-trade",
        "category" => "orderExecution",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "detail" => { "isin" => "HELD001", "quantity" => "1", "amount" => "10" }
      }
    ] + (1..3).map do |i|
      {
        "id" => "sold-#{i}",
        "category" => "orderExecution",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "detail" => { "isin" => "SOLD#{i}", "quantity" => "-1", "amount" => "10" }
      }
    end)

    stub_const = Provider::TradeRepublicClient.const_get(:MAX_INSTRUMENT_LOOKUPS)
    Provider::TradeRepublicClient.send(:remove_const, :MAX_INSTRUMENT_LOOKUPS)
    Provider::TradeRepublicClient.const_set(:MAX_INSTRUMENT_LOOKUPS, 2)

    begin
      symbols = @client.send(:enrich_trade_instrument_symbols, Object.new, events, known_symbols: known)
    ensure
      Provider::TradeRepublicClient.send(:remove_const, :MAX_INSTRUMENT_LOOKUPS)
      Provider::TradeRepublicClient.const_set(:MAX_INSTRUMENT_LOOKUPS, stub_const)
    end

    assert_equal [ "SOLD1", "SOLD2" ], looked_up
    refute_includes looked_up, "HELD001"
    assert_equal "HOLD", symbols.dig("HELD001", "symbol")
    assert_equal "T1", symbols.dig("SOLD1", "symbol")
    assert_equal "T2", symbols.dig("SOLD2", "symbol")
    assert_nil symbols["SOLD3"]
    assert_nil events.find { |e| e["id"] == "sold-3" }.dig("detail", "symbol")
  end

  test "enrich_trade_instrument_symbols ignores ISIN-echo symbols and failed lookups" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      case payload[:id]
      when "ECHO001"
        {
          "exchanges" => [
            { "slug" => "TIB", "symbolAtExchange" => "ECHO001", "active" => true }
          ]
        }
      when "FAIL001"
        raise Provider::TradeRepublicClient::ProviderUnavailable, "instrument unavailable"
      else
        {}
      end
    end

    events = [
      {
        "id" => "echo",
        "category" => "orderExecution",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "detail" => { "isin" => "ECHO001", "quantity" => "-1", "amount" => "10" }
      },
      {
        "id" => "fail",
        "category" => "orderExecution",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "detail" => { "isin" => "FAIL001", "quantity" => "-1", "amount" => "10" }
      }
    ]

    symbols = @client.send(:enrich_trade_instrument_symbols, Object.new, events, known_symbols: {})

    assert_empty symbols
    assert_nil events.first.dig("detail", "symbol")
    assert_nil events.last.dig("detail", "symbol")
  end

  test "enrich_trade_instrument_symbols looks up stored ISINs absent from the delta events" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      if payload[:type] == "instrument" && payload[:id] == "NL0000303709"
        {
          "exchanges" => [
            { "slug" => "XETR", "symbolAtExchange" => "ABN", "active" => true }
          ]
        }
      else
        {}
      end
    end

    symbols = @client.send(
      :enrich_trade_instrument_symbols,
      Object.new,
      [],
      known_symbols: {},
      extra_isins: [ "NL0000303709" ]
    )

    assert_equal "ABN", symbols.dig("NL0000303709", "symbol")
    assert_equal "XETR", symbols.dig("NL0000303709", "exchange_slug")
  end

  test "bonds skip the shared BOND listing and are named by issuer, coupon and maturity" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      requested << payload[:type]
      case payload[:type]
      when "instrument"
        {
          "name" => "ITALIEN 19/40",
          "shortName" => "Mar 2040",
          "typeId" => "bond",
          "bondInfo" => { "issuerName" => "Italy", "interestRate" => 0.031, "interestRateType" => "FIXED_INTEREST_RATE" },
          "exchanges" => [
            { "slug" => "LSX", "symbolAtExchange" => "BOND", "active" => true },
            { "slug" => "XFRA", "symbolAtExchange" => "FIT537715", "active" => false }
          ]
        }
      when "ticker"
        { "last" => { "price" => "84.04" } }
      else
        {}
      end
    end

    positions, warnings = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "bonds", "positions" => [
          { "instrumentId" => "IT0005377152", "name" => "März 2040", "netSize" => "2677.95", "averageBuyIn" => "0.927073" }
        ] }
      ]
    }, known_instrument_symbols: { "IT0005377152" => { "symbol" => "BOND", "exchange_slug" => "LSX" } })

    assert_empty warnings
    assert_includes requested, "instrument"
    position = positions.first
    assert_equal "Italy 3.1% Mar 2040", position["name"]
    assert_equal "bond", position["instrument_type"]
    assert_nil position["symbol"]
    assert_nil position["exchange_slug"]
  end

  test "bonds keep the portfolio name when the instrument subscription fails" do
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      raise Provider::TradeRepublicClient::ProviderUnavailable, "instrument unavailable" if payload[:type] == "instrument"

      { "last" => { "price" => "84.04" } }
    end

    positions, = @client.send(:normalize_positions, Object.new, {
      "categories" => [
        { "categoryType" => "bonds", "positions" => [
          { "instrumentId" => "IT0005377152", "name" => "März 2040", "netSize" => "2677.95" }
        ] }
      ]
    })

    assert_equal "März 2040", positions.first["name"]
    assert_equal "bond", positions.first["instrument_type"]
  end

  test "pick_instrument_exchange_symbol ignores bond listings" do
    payload = {
      "typeId" => "bond",
      "exchanges" => [ { "slug" => "LSX", "symbolAtExchange" => "BOND", "active" => true } ]
    }

    assert_nil @client.send(:pick_instrument_exchange_symbol, payload, "FR0014001NN8")
  end

  test "normalize_event_detail reads a bond purchase from the nested breakdown" do
    detail = @client.send(:normalize_event_detail, bond_purchase_detail, item: { "title" => "März 2040", "subtitle" => "Kauforder" })

    assert_equal "IT0005377152", detail["isin"]
    assert_equal "2677.95", detail["quantity"]
    assert_equal "0.9267", detail["price"]
    assert_equal "2498.31", detail["amount"]
    assert_equal "1.0", detail["fees"]
    assert_equal "bond", detail["instrument_type"]
    assert_equal "2481.66", (BigDecimal(detail["quantity"]) * BigDecimal(detail["price"])).round(2).to_s("F")
  end

  test "normalize_event_detail signs a bond sale negative" do
    detail = @client.send(:normalize_event_detail, bond_purchase_detail, item: { "title" => "März 2040", "subtitle" => "Verkaufsorder" })

    assert_equal "-2677.95", detail["quantity"]
  end

  test "share trades do not pick up bond titles" do
    detail = @client.send(:normalize_event_detail, {
      "sections" => [
        { "title" => "Übersicht", "data" => [
          { "title" => "Aktien", "detail" => { "text" => "2" } },
          { "title" => "Quotation", "detail" => { "text" => "50 %" } },
          { "title" => "Summe", "detail" => { "text" => "9,99 €" } },
          { "title" => "Gesamt", "detail" => { "text" => "1.024,92 €" } }
        ] },
        { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "IE00B5BMR087" } } } } ] }
      ]
    }, item: { "title" => "Core S&P 500", "subtitle" => "Kauforder" })

    assert_equal "1024.92", detail["amount"]
    assert_equal "512.46", detail["price"]
    assert_nil detail["instrument_type"]
  end

  test "rows of a nested untitled table do not override the share trade overview" do
    breakdown = {
      "sections" => [
        { "type" => "table", "data" => [
          { "title" => "Aktien", "detail" => { "text" => "99" } },
          { "title" => "Kurs", "detail" => { "text" => "1,00 €" } },
          { "title" => "Gesamt", "detail" => { "text" => "5,00 €" } }
        ] }
      ]
    }
    detail = @client.send(:normalize_event_detail, {
      "sections" => [
        { "title" => "Übersicht", "type" => "table", "data" => [
          { "title" => "Aktien", "detail" => { "text" => "2" } },
          { "title" => "Kurs", "detail" => { "text" => "511,96 €" } },
          {
            "title" => "Transaktion",
            "detail" => { "text" => "1.023,92 €", "action" => { "type" => "infoPage", "payload" => breakdown } }
          },
          { "title" => "Gesamt", "detail" => { "text" => "1.024,92 €" } }
        ] },
        { "data" => [ { "detail" => { "action" => { "payload" => { "instrumentId" => "IE00B5BMR087" } } } } ] }
      ]
    }, item: { "title" => "Core S&P 500", "subtitle" => "Kauforder" })

    assert_equal "2.0", detail["quantity"]
    assert_equal "511.96", detail["price"]
    assert_equal "1024.92", detail["amount"]
  end

  test "a nested untitled table does not supply a missing share trade price" do
    fx_breakdown = {
      "sections" => [
        { "type" => "table", "data" => [ { "title" => "Kurs", "detail" => { "text" => "1,0850" } } ] }
      ]
    }
    detail = @client.send(:normalize_event_detail, {
      "sections" => [
        { "title" => "Übersicht", "type" => "table", "data" => [
          { "title" => "Aktien", "detail" => { "text" => "2" } },
          {
            "title" => "Wechselkurs",
            "detail" => { "text" => "1,0850", "action" => { "type" => "infoPage", "payload" => fx_breakdown } }
          },
          { "title" => "Gesamt", "detail" => { "text" => "1.024,92 €" } }
        ] }
      ]
    }, item: { "title" => "Core S&P 500", "subtitle" => "Kauforder" })

    assert_equal "512.46", detail["price"]
  end

  test "normalize_event_detail reads an English bond purchase" do
    # Sure connects with locale "en", so this is the detail it actually receives.
    detail = @client.send(:normalize_event_detail, bond_purchase_detail_en, item: { "title" => "Mar 2040", "subtitle" => "Buy Order" })

    assert_equal "IT0005377152", detail["isin"]
    assert_equal "2677.95", detail["quantity"]
    assert_equal "0.9267", detail["price"]
    assert_equal "2498.31", detail["amount"]
    assert_equal "1.0", detail["fees"]
    assert_equal "bond", detail["instrument_type"]
  end

  test "an English bond purchase takes its total from the breakdown" do
    raw = bond_purchase_detail_en
    raw["sections"][1]["data"].reject! { |row| row["title"] == "Total" }

    detail = @client.send(:normalize_event_detail, raw, item: { "title" => "Mar 2040", "subtitle" => "Buy Order" })

    assert_equal "2498.31", detail["amount"]
  end

  test "bond_name combines issuer, fixed coupon and maturity" do
    italy = { "name" => "ITALIEN 19/40", "shortName" => "Mar 2040",
              "bondInfo" => { "issuerName" => "Italy", "interestRate" => "0.031", "interestRateType" => "FIXED_INTEREST_RATE" } }
    france = { "name" => "FRANKREICH 21/72", "shortName" => "May 2072",
               "bondInfo" => { "issuerName" => "France", "interestRate" => 0.005, "interestRateType" => "FIXED_INTEREST_RATE" } }
    zero = { "shortName" => "Feb 2030",
             "bondInfo" => { "issuerName" => "Germany", "interestRate" => "0", "interestRateType" => "FIXED_INTEREST_RATE" } }

    assert_equal "Italy 3.1% Mar 2040", @client.send(:bond_name, italy)
    assert_equal "France 0.5% May 2072", @client.send(:bond_name, france)
    assert_equal "Germany 0% Feb 2030", @client.send(:bond_name, zero)
  end

  test "bond_name leaves out a coupon that is not fixed or not a number" do
    floating = { "name" => "ITALIEN 19/40", "shortName" => "Mar 2040",
                 "bondInfo" => { "issuerName" => "Italy", "interestRate" => "0.031", "interestRateType" => "FLOATING_INTEREST_RATE" } }
    unparseable = { "name" => "ITALIEN 19/40", "shortName" => "Mar 2040",
                    "bondInfo" => { "issuerName" => "Italy", "interestRate" => "n/a", "interestRateType" => "FIXED_INTEREST_RATE" } }

    assert_equal "Italy Mar 2040", @client.send(:bond_name, floating)
    assert_equal "Italy Mar 2040", @client.send(:bond_name, unparseable)
  end

  test "bond_name falls back to the instrument name without an issuer" do
    assert_equal "ITALIEN 19/40", @client.send(:bond_name, { "name" => "ITALIEN 19/40", "shortName" => "Mar 2040" })
    assert_equal "ITALIEN 19/40", @client.send(:bond_name, { "name" => "ITALIEN 19/40", "shortName" => "Mar 2040", "bondInfo" => "n/a" })
    assert_nil @client.send(:bond_name, nil)
  end

  test "bond_placeholder_listing? only matches BOND on LSX" do
    assert Provider::TradeRepublicClient.bond_placeholder_listing?("BOND", "LSX")
    assert Provider::TradeRepublicClient.bond_placeholder_listing?(" bond ", "lsx")
    assert_not Provider::TradeRepublicClient.bond_placeholder_listing?("BOND", "XETR")
    assert_not Provider::TradeRepublicClient.bond_placeholder_listing?("BAS", "LSX")
  end

  test "enrich_trade_instrument_symbols does not look up bond trades" do
    looked_up = []
    @client.define_singleton_method(:instrument_exchange_symbol) do |_websocket, isin|
      looked_up << isin
      nil
    end
    @client.define_singleton_method(:instrument_name) { |_websocket, _isin| "ITALIEN 19/40" }
    unresolved = []
    events = [
      {
        "id" => "buy-bond",
        "eventType" => "TRADING_TRADE_EXECUTED",
        "category" => "orderExecution",
        "detail" => { "isin" => "IT0005377152", "quantity" => "2677.95", "instrument_type" => "bond" }
      }
    ]

    @client.send(:enrich_trade_instrument_symbols, Object.new, events, unresolved: unresolved)

    assert_empty looked_up
    assert_empty unresolved
    assert_nil events.first.dig("detail", "symbol")
    assert_equal "ITALIEN 19/40", events.first.dig("detail", "instrument_name")
  end

  test "enrich_trade_instrument_symbols stamps the instrument name on bond trades once per ISIN" do
    requested = []
    @client.define_singleton_method(:subscribe) do |_websocket, *args, **kwargs|
      payload = (args.first || kwargs).with_indifferent_access
      requested << payload[:id] if payload[:type] == "instrument"
      next {} unless payload[:id] == "IT0005377152"

      {
        "name" => "ITALIEN 19/40",
        "shortName" => "Mar 2040",
        "typeId" => "bond",
        "bondInfo" => { "issuerName" => "Italy", "interestRate" => "0.031", "interestRateType" => "FIXED_INTEREST_RATE" }
      }
    end
    bond = ->(id, isin, extra = {}) {
      {
        "id" => id,
        "eventType" => "TRADING_TRADE_EXECUTED",
        "category" => "orderExecution",
        "detail" => { "isin" => isin, "quantity" => "1000", "instrument_type" => "bond" }.merge(extra)
      }
    }
    events = [
      bond.call("buy", "IT0005377152"),
      bond.call("sell", "IT0005377152"),
      bond.call("named", "FR0014001NN8", "instrument_name" => "FRANKREICH 21/72"),
      bond.call("unknown", "DE0001102580")
    ]

    @client.send(:enrich_trade_instrument_symbols, Object.new, events)

    assert_equal %w[IT0005377152 DE0001102580], requested
    assert_equal [ "Italy 3.1% Mar 2040", "Italy 3.1% Mar 2040", "FRANKREICH 21/72", nil ],
      events.map { |event| event.dig("detail", "instrument_name") }
  end

  test "bond instrument names stay within the instrument lookup budget" do
    requested = 0
    @client.define_singleton_method(:subscribe) do |_websocket, *_args, **_kwargs|
      requested += 1
      { "name" => "Bond" }
    end
    events = (1..3).map do |index|
      { "id" => "buy-#{index}", "detail" => { "isin" => "XS000000000#{index}", "instrument_type" => "bond" } }
    end

    @client.send(:stamp_bond_instrument_names!, Object.new, events, budget: 2)

    assert_equal 2, requested
    assert_nil events.last.dig("detail", "instrument_name")
  end

  test "bond names already looked up are stamped after the lookup budget is spent" do
    @client.define_singleton_method(:instrument_name) { |_websocket, isin| "Bond #{isin}" }
    events = [
      { "id" => "buy-a", "detail" => { "isin" => "XS0000000001", "instrument_type" => "bond" } },
      { "id" => "buy-b", "detail" => { "isin" => "XS0000000002", "instrument_type" => "bond" } },
      { "id" => "sell-a", "detail" => { "isin" => "XS0000000001", "instrument_type" => "bond" } }
    ]

    @client.send(:stamp_bond_instrument_names!, Object.new, events, budget: 1)

    assert_equal [ "Bond XS0000000001", nil, "Bond XS0000000001" ],
      events.map { |event| event.dig("detail", "instrument_name") }
  end

  test "a WAF rejection of the account request is not an expired session" do
    session = mock
    session.expects(:get).with("/api/v2/auth/account").returns(waf_rejection)
    @client.define_singleton_method(:new_session) { |**| session }

    assert_raises(Provider::TradeRepublicClient::WafRequired) do
      @client.sync(session_txt: '{"tr_session":"s"}')
    end
  end

  test "a rejected account request without an error object is an expired session" do
    [ "null", "[]" ].each do |body|
      session = mock
      session.expects(:get).with("/api/v2/auth/account").returns(rejection("403", body))
      @client.define_singleton_method(:new_session) { |**| session }

      assert_equal "session_expired", @client.sync(session_txt: '{"tr_session":"s"}').data["status"]
    end
  end

  private

    def transfer_item(id: "transfer-1", event_type: "PAYMENT_INBOUND")
      {
        "id" => id,
        "timestamp" => "2026-08-01T11:00:00Z",
        "title" => "Max Mustermann",
        "subtitle" => "Completed",
        "eventType" => event_type,
        "amount" => { "value" => 50.0, "currency" => "EUR" }
      }
    end

    # A transfer's detail: header, "Overview" table, the optional untitled
    # note section, then the status steps.
    def transfer_detail(note:)
      sections = [
        { "title" => "You received €50.00", "type" => "header", "data" => { "status" => "executed" } },
        { "title" => "Overview", "type" => "table", "data" => [
          { "title" => "Sender", "detail" => { "text" => "Max Mustermann", "type" => "text" } },
          { "title" => "IBAN", "detail" => { "text" => "DE00 0000 0000 0000 0000 00", "type" => "text" } }
        ] },
        { "title" => "Status", "type" => "steps", "data" => [ { "title" => "Received", "detail" => { "text" => "01 Aug" } } ] },
        { "title" => "Documents", "type" => "documents", "data" => [] }
      ]
      sections.insert(2, { "type" => "note", "data" => { "text" => note } }) unless note.nil?
      { "id" => "transfer-1", "sections" => sections }
    end

    # Same shape as bond_purchase_detail, in English, as Sure receives it.
    def bond_purchase_detail_en
      row = ->(title, text) { { "title" => title, "detail" => { "text" => text, "type" => "text" }, "style" => "plain" } }
      breakdown = {
        "id" => "00000000-0000-0000-0000-000000000000",
        "sections" => [
          { "title" => "Transaction", "type" => "title" },
          { "type" => "table", "data" => [
            row.call("Face value", "€2,677.95"),
            row.call("Quotation", "92.67 %"),
            row.call("Accrued interest", "€18.35"),
            row.call("Total", "€2,498.31")
          ] }
        ]
      }

      {
        "id" => "bond-purchase-en",
        "sections" => [
          {
            "title" => "You invested €2,498.31",
            "type" => "header",
            "data" => { "subtitleText" => "18 Nov 2025 · 11:19 AM", "status" => "executed" },
            "action" => { "type" => "instrumentDetail", "payload" => "IT0005377152" }
          },
          { "title" => "Overview", "type" => "table", "data" => [
            { "title" => "Buy", "detail" => { "text" => "Executed", "functionalStyle" => "EXECUTED", "type" => "status" } },
            row.call("Asset", "Mar 2040"),
            {
              "title" => "Transaction",
              "detail" => {
                "text" => "€2,481.66",
                "type" => "text",
                "action" => { "type" => "infoPage", "payload" => breakdown, "displayMode" => "bottomSheet" }
              }
            },
            row.call("Fee", "€1.00"),
            row.call("Total", "€2,498.31")
          ] }
        ]
      }
    end

    # Trimmed from a real Trade Republic bond purchase shared in #4012.
    def bond_purchase_detail
      row = ->(title, text) { { "title" => title, "detail" => { "text" => text, "type" => "text" }, "style" => "plain" } }
      breakdown = {
        "id" => "00000000-0000-0000-0000-000000000000",
        "sections" => [
          { "title" => "Transaktion", "type" => "title" },
          { "type" => "table", "data" => [
            row.call("Nennwert", "2.677,95 €"),
            row.call("Quotation", "92,67 %"),
            row.call("Stückzinsen", "18,35 €"),
            row.call("Summe", "2.498,31 €")
          ] }
        ]
      }

      {
        "id" => "bond-purchase",
        "sections" => [
          {
            "title" => "Du hast 2.498,31 € investiert",
            "type" => "header",
            "data" => { "subtitleText" => "18 Nov. 2025 · 11:19", "status" => "executed" },
            "action" => { "type" => "instrumentDetail", "payload" => "IT0005377152" }
          },
          { "title" => "Übersicht", "type" => "table", "data" => [
            { "title" => "Kauf", "detail" => { "text" => "Ausgeführt", "functionalStyle" => "EXECUTED", "type" => "status" } },
            row.call("Asset", "März 2040"),
            {
              "title" => "Transaktion",
              "detail" => {
                "text" => "2.481,66 €",
                "type" => "text",
                "action" => { "type" => "infoPage", "payload" => breakdown, "displayMode" => "bottomSheet" }
              }
            },
            row.call("Gebühr", "1,00 €"),
            row.call("Summe", "2.498,31 €")
          ] }
        ]
      }
    end

    # Trimmed from a real Trade Republic stock bonus (ACQUISITION_TRADE_PERK).
    def stock_bonus_detail
      row = ->(title, text) { { "title" => title, "detail" => { "text" => text, "type" => "text" }, "style" => "plain" } }

      {
        "id" => "stock-bonus",
        "sections" => [
          {
            "title" => "Amazon.com stock bonus",
            "type" => "header",
            "data" => { "icon" => { "asset" => "logos/US0231351067/v2", "badge" => nil }, "status" => "executed" }
          },
          { "title" => "Overview", "type" => "table", "data" => [
            { "title" => "Buy", "detail" => { "text" => "Completed", "functionalStyle" => "EXECUTED", "type" => "status" } },
            row.call("Asset", "Amazon.com"),
            {
              "title" => "Transaction",
              "detail" => { "text" => "0.055 × € 182.46", "displayValue" => { "text" => "€ 182.46", "prefix" => "0.055 ×" }, "type" => "text" }
            },
            row.call("Fee", "Free"),
            row.call("Total", "€ 10.04")
          ] }
        ]
      }
    end

    def timeline_pass(events, newest_event_id, outcome: :finished)
      Provider::TradeRepublicClient::TimelinePass.new(events: events, newest_event_id: newest_event_id, warnings: [], outcome: outcome, cursor: nil)
    end

    # Serves timelineTransactions pages keyed by their `after` cursor as
    # [event id, timestamp, next cursor]; a nil id is an empty page and the
    # activity log is empty.
    def stub_timeline_pages(pages)
      @client.define_singleton_method(:subscribe) do |_websocket, payload|
        next { "items" => [], "cursors" => {} } unless payload[:type] == "timelineTransactions"

        id, timestamp, after = pages.fetch(payload[:after])
        items = id ? [ { "id" => id, "timestamp" => timestamp } ] : []
        { "items" => items, "cursors" => { "after" => after }.compact }
      end
    end

    # Drives the real sync_once against a stubbed account response and an
    # already connected websocket; subscriptions come from the test's stub.
    def stub_sync_session(account: {})
      account_response = Net::HTTPOK.new("1.1", "200", "OK")
      account_response.stubs(:body).returns({ securitiesAccountNumber: "SEC-1", currency: "EUR" }.merge(account).to_json)
      session = stub(get: account_response, websocket_headers: {}, cookies_blob: "session")
      @client.stubs(:new_session).returns(session)
      websocket = stub(send_text: nil, receive: "connected", close: nil)
      Provider::TradeRepublicWebsocket.stubs(:new).returns(stub(connect: websocket))
    end

    def stub_failing_backfill_page
      @client.define_singleton_method(:subscribe) do |_websocket, payload|
        raise Provider::TradeRepublicClient::ProviderUnavailable, "subscription failed" if payload[:after] == "page-9"

        if payload[:type] == "timelineTransactions"
          { "items" => [ { "id" => "tx-known", "timestamp" => "2026-08-02" } ], "cursors" => { "after" => "page-2" } }
        else
          { "items" => [], "cursors" => {} }
        end
      end
    end

    def waf_rejection
      rejection("403", { "errorCode" => "WAF_TOKEN_REQUIRED" }.to_json)
    end

    def rejection(code, body)
      response_class = Struct.new(:code, :body) do
        def is_a?(klass)
          klass == Net::HTTPSuccess ? false : super
        end

        def [](_header) = nil
      end
      response_class.new(code, body)
    end
end
