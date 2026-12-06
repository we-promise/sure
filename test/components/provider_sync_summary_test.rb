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

    assert_not_includes render_summary(stats, show_account_counts: false), health
    assert_includes render_summary(stats, show_account_counts: true), health
  end

  private
    def render_summary(stats, show_account_counts:, activities_pending: false)
      item = Struct.new(:last_synced_at).new(1.hour.ago)
      ApplicationController.render(
        ProviderSyncSummary.new(
          stats: stats, provider_item: item, activities_pending: activities_pending,
          show_account_details: show_account_counts, show_account_counts: show_account_counts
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
