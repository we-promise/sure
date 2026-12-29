# frozen_string_literal: true

# View helpers for SimpleFin UI rendering
module SimplefinItemsHelper
  def simplefin_visible_balance_accounts(item, visible_accounts)
    visible_ids = visible_accounts.map(&:id).to_set
    provider_accounts = if @simplefin_balance_accounts_map
      @simplefin_balance_accounts_map.fetch(item.id, [])
    else
      item.simplefin_accounts.includes(:account, :linked_account)
    end

    provider_accounts.select { |account| visible_ids.include?(account.current_account&.id) }
  end

  # Builds a compact tooltip text summarizing sync errors from a stats hash.
  # The stats structure comes from SimplefinItem::Importer and Sync records.
  # Returns nil when there is nothing meaningful to display.
  #
  # Example structure:
  #   {
  #     "total_errors" => 3,
  #     "errors" => [ { "name" => "Chase", "message" => "Timeout" }, ... ],
  #     "error_buckets" => { "auth" => 1, "api" => 2 }
  #   }
  def simplefin_error_tooltip(stats)
    return nil unless stats.is_a?(Hash)

    total_errors = stats["total_errors"].to_i
    return nil if total_errors.zero?

    # Build a small, de-duplicated sample of messages with counts
    grouped = Array(stats["errors"]).map { |e|
      name = (e[:name] || e["name"]).to_s
      msg  = (e[:message] || e["message"]).to_s
      text = name.present? ? "#{name}: #{msg}" : msg
      text.strip
    }.reject(&:blank?).tally

    sample = grouped.first(2).map { |text, count| count > 1 ? "#{text} (×#{count})" : text }.join(" • ")

    buckets = stats["error_buckets"] || {}
    bucket_text = if buckets.present?
      buckets.map { |k, v| "#{k}: #{v}" }.join(", ")
    end

    parts = [ "Errors: ", total_errors.to_s ]
    parts << " (#{bucket_text})" if bucket_text.present?
    parts << " — #{sample}" if sample.present?
    parts.join
  end

  # Human-friendly relative-time phrase for an activity badge. Returns nil for
  # a nil input so callers can fall through to "no activity" copy.
  def activity_when(time, now: Time.current)
    return nil if time.blank?
    days = ((now.to_i - time.to_i) / 86_400).floor
    case days
    when ..0 then t("simplefin_items.setup_accounts.activity.today")
    when 1 then t("simplefin_items.setup_accounts.activity.yesterday")
    else t("simplefin_items.setup_accounts.activity.days_ago", count: days)
    end
  end
end
