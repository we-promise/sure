# frozen_string_literal: true

# Reusable sync summary component for provider items.
#
# This component displays sync statistics in a collapsible panel that can be used
# by any provider (SimpleFIN, Plaid, Lunchflow, etc.) to show their sync results.
#
# @example Basic usage
#   <%= render ProviderSyncSummary.new(
#     stats: @sync_stats,
#     provider_item: @plaid_item
#   ) %>
#
# @example With custom institution count
#   <%= render ProviderSyncSummary.new(
#     stats: @sync_stats,
#     provider_item: @simplefin_item,
#     institutions_count: @simplefin_item.connected_institutions.size
#   ) %>
#
class ProviderSyncSummary < ViewComponent::Base
  attr_reader :stats, :provider_item, :institutions_count, :activities_pending, :show_account_details, :show_account_counts, :connection_errors

  # @param stats [Hash] The sync statistics hash from sync.sync_stats
  # @param provider_item [Object] The provider item (must respond to last_synced_at)
  # @param institutions_count [Integer, nil] Optional count of connected institutions
  # @param activities_pending [Boolean] Whether activities are still being fetched in background
  # @param show_account_details [Boolean] Whether the viewer may see every account on
  #   the connection. The detail lists name accounts and transactions from the last
  #   sync, so a member shared only some of them gets the counts without the names
  #   (#3630).
  # @param show_account_counts [Boolean] Whether the viewer may see the connection's
  #   account counts. False hides the Accounts section and the sync's figures
  #   (transactions, holdings, trades and health), which are totals over every
  #   account; a rate limit, the connection's own errors and the
  #   activities-pending indicator still show.
  # @param connection_errors [Array<String>] The connection's own sync errors,
  #   shown in place of the stats' errors. Every viewer learns of them, but
  #   their messages can name or count accounts, so a viewer without
  #   show_account_details gets a generic label instead.
  def initialize(stats:, provider_item:, institutions_count: nil, activities_pending: false, show_account_details: true, show_account_counts: true, connection_errors: [])
    @stats = stats || {}
    @provider_item = provider_item
    @institutions_count = institutions_count
    @activities_pending = activities_pending
    @show_account_details = show_account_details
    @show_account_counts = show_account_counts
    @connection_errors = connection_errors
  end

  def activities_pending?
    @activities_pending
  end

  # A viewer who may not see the counts gets the panel only when it has
  # something else to show them.
  def render?
    return false unless stats.present? || connection_errors.any?

    show_account_counts || rate_limited? || activities_pending? || connection_errors.any?
  end

  # Account statistics
  def total_accounts
    stats["total_accounts"].to_i
  end

  def linked_accounts
    stats["linked_accounts"].to_i
  end

  def unlinked_accounts
    stats["unlinked_accounts"].to_i
  end

  # Transaction statistics
  def tx_seen
    stats["tx_seen"].to_i
  end

  def tx_imported
    stats["tx_imported"].to_i
  end

  def tx_updated
    stats["tx_updated"].to_i
  end

  def tx_skipped
    stats["tx_skipped"].to_i
  end

  def has_transaction_stats?
    show_account_counts && (stats.key?("tx_seen") || stats.key?("tx_imported") || stats.key?("tx_updated"))
  end

  # Skip statistics (protected entries not overwritten)
  def has_skipped_entries?
    show_account_counts && tx_skipped > 0
  end

  def skip_summary
    stats["skip_summary"] || {}
  end

  def skip_details
    return [] unless show_account_details
    stats["skip_details"] || []
  end

  # Holdings statistics
  def holdings_found
    stats["holdings_found"].to_i
  end

  def holdings_processed
    stats["holdings_processed"].to_i
  end

  def has_holdings_stats?
    show_account_counts && (stats.key?("holdings_found") || stats.key?("holdings_processed"))
  end

  def holdings_label_key
    stats.key?("holdings_processed") ? "processed" : "found"
  end

  def holdings_count
    stats.key?("holdings_processed") ? holdings_processed : holdings_found
  end

  # Trades statistics (investment activities like buy/sell)
  def trades_imported
    stats["trades_imported"].to_i
  end

  def trades_skipped
    stats["trades_skipped"].to_i
  end

  def has_trades_stats?
    show_account_counts && (stats.key?("trades_imported") || stats.key?("trades_skipped"))
  end

  # Returns the CSS color class for a data quality detail severity
  # @param severity [String] The severity level ("warning", "error", or other)
  # @return [String] The Tailwind CSS class for the color
  def severity_color_class(severity)
    case severity
    when "warning" then "text-warning"
    when "error" then "text-destructive"
    else "text-secondary"
    end
  end

  # Health statistics
  def rate_limited?
    stats["rate_limited"].present? || stats["rate_limited_at"].present?
  end

  def rate_limited_label
    elapsed = rate_limited_ago
    return t("provider_sync_summary.health.rate_limited", time_ago: elapsed) if elapsed

    t("provider_sync_summary.health.rate_limited_recently", fallback: false,
      default: t("provider_sync_summary.health.rate_limited", time_ago: t("provider_sync_summary.health.recently")))
  end

  def rate_limited_ago
    return nil unless stats["rate_limited_at"].present?

    begin
      helpers.time_ago_in_words(Time.parse(stats["rate_limited_at"]))
    rescue StandardError
      nil
    end
  end

  def total_errors
    connection_errors.any? ? connection_errors.size : stats["total_errors"].to_i
  end

  def import_started?
    stats["import_started"].present?
  end

  def has_errors?
    connection_errors.any? || (show_account_counts && total_errors > 0)
  end

  def error_details
    return connection_errors.map { |message| { "message" => show_account_details ? message : t("provider_sync_summary.health.sync_failed") } } if connection_errors.any?
    return [] unless show_account_details
    stats["errors"] || []
  end

  def error_buckets
    stats["error_buckets"] || {}
  end

  # Stale pending transactions (auto-excluded)
  def stale_pending_excluded
    stats["stale_pending_excluded"].to_i
  end

  def has_stale_pending?
    show_account_counts && stale_pending_excluded > 0
  end

  def stale_pending_details
    return [] unless show_account_details
    stats["stale_pending_details"] || []
  end

  # Stale unmatched pending (need manual review - couldn't be automatically matched)
  def stale_unmatched_pending
    stats["stale_unmatched_pending"].to_i
  end

  def has_stale_unmatched_pending?
    show_account_counts && stale_unmatched_pending > 0
  end

  def stale_unmatched_details
    return [] unless show_account_details
    stats["stale_unmatched_details"] || []
  end

  # Pending→posted reconciliation stats
  def pending_reconciled
    stats["pending_reconciled"].to_i
  end

  def has_pending_reconciled?
    show_account_counts && pending_reconciled > 0
  end

  def pending_reconciled_details
    return [] unless show_account_details
    stats["pending_reconciled_details"] || []
  end

  # Duplicate suggestions needing user review
  def duplicate_suggestions_created
    stats["duplicate_suggestions_created"].to_i
  end

  def has_duplicate_suggestions_created?
    show_account_counts && duplicate_suggestions_created > 0
  end

  def duplicate_suggestions_details
    return [] unless show_account_details
    stats["duplicate_suggestions_details"] || []
  end

  # Data quality / warnings
  def data_warnings
    stats["data_warnings"].to_i
  end

  def notices
    stats["notices"].to_i
  end

  def data_quality_details
    return [] unless show_account_details
    stats["data_quality_details"] || []
  end

  def has_data_quality_issues?
    show_account_counts && (data_warnings > 0 || notices > 0 || data_quality_details.any?)
  end

  # Last sync time
  def last_synced_at
    provider_item.last_synced_at
  end

  def last_synced_ago
    return nil unless last_synced_at

    helpers.time_ago_in_words(last_synced_at)
  end
end
