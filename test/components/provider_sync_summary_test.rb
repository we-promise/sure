require "test_helper"

# The sync's figures are totals over every account on the connection, so only a
# viewer who may see its account counts gets them.
class ProviderSyncSummaryTest < ActiveSupport::TestCase
  STATS = {
    "tx_seen" => 11, "tx_imported" => 12, "tx_updated" => 13, "tx_skipped" => 14,
    "holdings_found" => 15, "trades_imported" => 16, "total_errors" => 17,
    "pending_reconciled" => 18, "duplicate_suggestions_created" => 19,
    "stale_pending_excluded" => 20, "stale_unmatched_pending" => 21,
    "data_warnings" => 22, "notices" => 23, "rate_limited_at" => 1.hour.ago.iso8601
  }.freeze

  # While activities are still being fetched the sections show without figures.
  test "a viewer who may not see the connection's counts gets none of the sync's figures" do
    figures = figures_shown(render_summary(STATS, show_account_counts: false))
    fetching = figures_shown(render_summary(STATS, show_account_counts: false, activities_pending: true))

    assert_equal figures.keys.index_with(false), figures
    assert_equal fetching.keys.index_with(false), fetching
  end

  test "a viewer who may see the connection's counts gets every figure" do
    figures = figures_shown(render_summary(STATS, show_account_counts: true))

    assert_equal figures.keys.index_with(true), figures
  end

  # With no errors recorded the summary says so; that claim covers every account.
  # The rate limit keeps the Health section shown to every viewer.
  test "only a viewer who may see the connection's counts is told there were no errors" do
    no_errors = I18n.t("provider_sync_summary.health.errors", count: 0)

    [ { "import_started" => true }, {} ].each do |extra|
      stats = { "tx_seen" => 1, "rate_limited_at" => 1.hour.ago.iso8601 }.merge(extra)

      assert_not_includes render_summary(stats, show_account_counts: false), no_errors, extra
      assert_includes render_summary(stats, show_account_counts: true), no_errors, extra
    end
  end

  test "the rate limit shows to every viewer" do
    assert_includes render_summary(STATS, show_account_counts: false), I18n.t("provider_sync_summary.health.title")
    assert_includes render_summary(STATS, show_account_counts: false), "Rate limited"
  end

  test "a viewer who may not see the connection's counts gets no Health section without a rate limit" do
    stats = STATS.except("rate_limited_at")
    health = I18n.t("provider_sync_summary.health.title")

    assert_not_includes render_summary(stats, show_account_counts: false, activities_pending: true), health
    assert_includes render_summary(stats, show_account_counts: true), health
  end

  # Every viewer is told the connection's own sync failed, in place of the stats'
  # errors, which stay hidden from a partial viewer. Its message can name or
  # count accounts, so only a viewer of every account gets the message itself.
  test "every viewer learns of the connection's own errors, and only a viewer of every account gets their messages" do
    stats = { "tx_seen" => 1, "total_errors" => 2, "errors" => [ { "message" => "Account 941 failed" }, { "message" => "Account 942 failed" } ] }
    own = { connection_errors: [ "Bank session 941 expired" ] }
    errors = ->(count) { I18n.t("provider_sync_summary.health.errors", count: count) }
    generic = I18n.t("provider_sync_summary.health.sync_failed")

    partial = render_summary(stats, show_account_counts: false, **own)
    admin = render_summary(stats, show_account_counts: true, **own)

    assert_equal [ false, true, true, false ], [ partial.include?("Bank session 941 expired"), partial.include?(generic), partial.include?(errors.call(1)), partial.include?("Account 941 failed") ]
    assert_equal [ true, false, true, false ], [ admin.include?("Bank session 941 expired"), admin.include?(generic), admin.include?(errors.call(1)), admin.include?(errors.call(2)) ]
  end

  # A viewer may see the connection's counts but not its account details: the
  # connection's own error still names no account, and neither do the stats'.
  test "a viewer who may see the counts but not the account details gets only the generic sync error" do
    stats = { "tx_seen" => 1, "total_errors" => 2, "errors" => [ { "message" => "Account 941 failed" } ] }
    own = { connection_errors: [ "Bank session 941 expired" ] }
    generic = I18n.t("provider_sync_summary.health.sync_failed")

    counts_only = render_summary(stats, show_account_counts: true, show_account_details: false, **own)

    assert_equal [ false, true, false ], [ counts_only.include?("Bank session 941 expired"), counts_only.include?(generic), counts_only.include?("Account 941 failed") ]
  end

  # A partial viewer would get an empty panel: no counts, and nothing else to show.
  test "a viewer who may not see the connection's counts gets no summary when it would be empty" do
    stats = STATS.except("rate_limited_at")

    assert_equal "", render_summary(stats, show_account_counts: false).strip
    assert_not_equal "", render_summary(stats, show_account_counts: true).strip
    assert_not_equal "", render_summary(stats, show_account_counts: false, activities_pending: true).strip
    assert_not_equal "", render_summary(stats, show_account_counts: false, connection_errors: [ "Bank session 941 expired" ]).strip
    assert_not_equal "", render_summary({}, show_account_counts: false, connection_errors: [ "Bank session 941 expired" ]).strip
  end

  test "Russian rate limit without a timestamp is a complete sentence" do
    I18n.with_locale(:ru) do
      html = render_summary({ "rate_limited" => true }, show_account_counts: true)

      assert_includes html, "Недавно достигнут лимит запросов."
      assert_not_includes html, "недавно назад"
    end
  end

  test "Russian rate limit with a timestamp keeps the elapsed-time suffix" do
    travel_to Time.zone.local(2026, 10, 26, 12) do
      I18n.with_locale(:ru) do
        html = render_summary({ "rate_limited_at" => 5.minutes.ago.iso8601 }, show_account_counts: true)

        assert_match(/Достигнут лимит запросов .+ назад\./, html)
      end
    end
  end

  test "a locale without the new sentence keeps its existing translated fallback" do
    I18n.with_locale(:de) do
      expected = I18n.t("provider_sync_summary.health.rate_limited",
        time_ago: I18n.t("provider_sync_summary.health.recently"))
      html = render_summary({ "rate_limited" => true }, show_account_counts: true)

      assert_includes html, expected
    end
  end

  private
    def render_summary(stats, show_account_counts:, show_account_details: show_account_counts, activities_pending: false, connection_errors: [])
      item = Struct.new(:last_synced_at).new(1.hour.ago)
      ApplicationController.render(
        ProviderSyncSummary.new(
          stats: stats, provider_item: item, activities_pending: activities_pending, connection_errors: connection_errors,
          show_account_details: show_account_details, show_account_counts: show_account_counts
        ),
        layout: false
      )
    end

    def figures_shown(html)
      t = ->(key, count) { ERB::Util.html_escape(I18n.t("provider_sync_summary.#{key}", count: count)) }
      {
        tx_seen: html.include?(t.call("transactions.seen", 11)),
        tx_imported: html.include?(t.call("transactions.imported", 12)),
        tx_updated: html.include?(t.call("transactions.updated", 13)),
        tx_protected: html.include?(t.call("transactions.protected", 14)),
        holdings: html.include?(t.call("holdings.found", 15)),
        trades: html.include?(t.call("trades.imported", 16)),
        errors: html.include?(t.call("health.errors", 17)),
        pending_reconciled: html.include?(t.call("health.pending_reconciled", 18)),
        duplicate_suggestions: html.include?(t.call("health.duplicate_suggestions", 19)),
        stale_pending: html.include?(t.call("health.stale_pending", 20)),
        stale_unmatched: html.include?(t.call("health.stale_unmatched", 21)),
        data_warnings: html.include?(t.call("health.data_warnings", 22)),
        notices: html.include?(t.call("health.notices", 23))
      }
    end
end
