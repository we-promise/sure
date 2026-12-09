# The sync examines its cached bank data once. Only dates are retained for the
# account summary, which never needs to decrypt transaction history or call a bank.
class SyncStats::PostedActivity
  def self.ledger_dates(account_ids)
    dates = Entry.where(account_id: account_ids, entryable_type: "Transaction")
      .excluding_pending.excluding_scheduled.group(:account_id).maximum(:date)
    account_ids.index_with { |id| dates[id] }
  end

  def initialize(provider_accounts, source:, start_date:, family:)
    @provider_accounts = provider_accounts
    @source = source
    @start_date = start_date
    @family = family
  end

  def dates_by_account
    links = @provider_accounts.joins(:account).merge(Account.visible)
      .select(:id, :raw_transactions_payload, "accounts.id AS ledger_account_id", "account_providers.id AS link_id")
    ledger = self.class.ledger_dates(links.map(&:ledger_account_id))
    reported = {}
    candidates = links.to_h do |link|
      latest, newer = bookings(link, ledger[link.ledger_account_id])
      reported[link.ledger_account_id] = latest
      [ link.ledger_account_id, newer ]
    end
    missing = missing_dates(candidates)

    links.to_h do |link|
      id = link.ledger_account_id
      [ id, { "link_id" => link.link_id, "provider" => reported[id]&.iso8601, "missing" => missing[id]&.iso8601 }.compact ]
    end
  end

  # Fill gaps in the current attempt with a date only. Older discrepancies
  # were checked against an older ledger and must not become current alerts.
  def fill_previous_dates!(stats_by_item, account_ids)
    return if account_ids.empty? || stats_by_item.empty?

    item_key = "#{@source}_item_id"
    links = @provider_accounts.joins(:account_provider)
      .where(account_providers: { account_id: account_ids })
      .select(:id, item_key, :updated_at, "account_providers.id AS link_id", "account_providers.account_id AS ledger_account_id")
    missing = links.reject do |link|
      dates = stats_by_item.dig(link[item_key], "posted_activity", link.ledger_account_id)
      dates && dates["link_id"] == link.link_id && dates["provider"].present?
    end
    return if missing.empty?

    previous = previous_observations(missing.map(&:link_id), stats_by_item.keys)
    legacy = cached_dates(missing.reject { |link| previous.key?(link.link_id) })
    missing.each do |link|
      date, observed_at = previous[link.link_id] || [ legacy[link.id], nil ]
      item_id = link[item_key]
      stats = stats_by_item.fetch(item_id) || {}
      dates = { "provider" => date, "observed_at" => observed_at }.compact
      stats_by_item[item_id] = stats.merge("posted_activity" => (stats["posted_activity"] || {}).merge(link.ledger_account_id => dates))
    end
  end

  private
    def previous_observations(link_ids, item_ids)
      type = @source == "enable_banking" ? "EnableBankingItem" : "LunchflowItem"
      # Only the newest dated measurement for each still-active link matters.
      # Keep the newer attempt's status and error exclusively in its own stats.
      Sync.where(syncable_type: type, syncable_id: item_ids)
        .joins(<<~SQL.squish)
          CROSS JOIN LATERAL jsonb_each(
            CASE WHEN jsonb_typeof(syncs.sync_stats::jsonb -> 'posted_activity') = 'object'
              THEN syncs.sync_stats::jsonb -> 'posted_activity' ELSE '{}'::jsonb END
          ) AS activity(account_id, dates)
        SQL
        .where("activity.dates->>'link_id' IN (?) AND activity.dates->>'provider' IS NOT NULL", link_ids)
        .order(Arel.sql("activity.dates->>'link_id', syncs.created_at DESC, syncs.id DESC"))
        .pluck(Arel.sql("DISTINCT ON (activity.dates->>'link_id') activity.dates->>'link_id'"),
          Arel.sql("activity.dates->>'provider'"), :created_at)
        .to_h { |link_id, date, time| [ link_id, [ date, @family.local_date(time).iso8601 ] ] }
    end

    # Before the first measured sync, old installations already have bank
    # snapshots. Read them together on a cache miss, without guessing whether
    # an older import skipped a row intentionally.
    def cached_dates(links)
      return {} if links.empty?

      version = links.map { |link| [ link.id, link.updated_at.utc.iso8601(6) ] }.sort
      Rails.cache.fetch([ "posted-bank-dates", @source, @family.timezone, version ], expires_in: 1.day) do
        @provider_accounts.where(id: links.map(&:id)).pluck(:id, :raw_transactions_payload).to_h do |id, payload|
          date = Array.wrap(payload).filter_map { |row| posted_date(row.with_indifferent_access) if row.is_a?(Hash) }.max
          [ id, date&.iso8601 ]
        end
      end
    end

    def bookings(link, ledger_date)
      latest = nil
      newer = []
      rows = Array.wrap(link.raw_transactions_payload).select { |row| row.is_a?(Hash) }
      identified = []
      rows.each_with_index do |raw, index|
        row = raw.with_indifferent_access
        date = posted_date(row)
        next unless date

        latest = date if !latest || date > latest
        next if (ledger_date && date <= ledger_date) || (@start_date && date < @start_date) || date > Date.current

        if @source == "enable_banking"
          identified << [ date, index ] unless EnableBankingEntry::Processor.identifierless?(row)
        elsif row[:id].present?
          newer << [ date, "lunchflow_#{row[:id]}" ]
        end
      end
      if identified.any?
        # Include every sibling and the linked account's existing plain and
        # suffixed entries, exactly as the importer does when deciding ownership.
        begin
          ids = EnableBankingEntry::Processor.external_ids_for(rows, account: link.current_account)
          identified.each { |date, index| newer << [ date, ids.fetch(index) ] }
        rescue ArgumentError, TypeError
          # A malformed sibling makes its id assignment uncertain. The confirmed
          # bank date is still useful without asserting that a booking is missing.
        end
      end
      [ latest, newer ]
    end

    def missing_dates(candidates)
      newer = candidates.reject { |_, rows| rows.empty? }
      return {} if newer.empty?

      # A protected, split, or converted entry may keep a different date. Old
      # ids can also survive in the snapshot after their entries were merged.
      ids = newer.values.flatten(1).map(&:last).uniq
      represented = Transaction.retired_provider_ids_by_account(newer.keys)
      entries = Entry.where(account_id: newer.keys, source: @source, external_id: ids)
      protected_entries = entries.where("entries.excluded OR entries.user_modified OR entries.import_locked OR entries.locked_attributes ? 'date'")
      entries.excluding_pending.or(protected_entries).pluck(:account_id, :external_id)
        .each { |account_id, id| represented[account_id].add(id) }

      newer.to_h do |account_id, rows|
        dates = rows.filter_map { |date, id| date unless represented[account_id].include?(id) }
        [ account_id, dates.max ]
      end
    end

    def posted_date(row)
      if @source == "enable_banking"
        return if row[:status].present? && row[:status] != "BOOK"
        return if row[:_pending] || EnableBankingEntry::Processor.pending_payload?(row)
        return unless row[:transaction_amount].is_a?(Hash) && row[:booking_date].present?

        amount = row.dig(:transaction_amount, :amount)
        date = row[:booking_date]
      else
        return unless [ false, "false", 0, "0" ].include?(row[:isPending])
        return if LunchflowEntry::Processor.unidentified_hold?(row)

        amount = row[:amount]
        date = row[:date]
      end
      return unless BigDecimal(amount.to_s, exception: false)&.finite?
      return unless date.is_a?(String)

      if date.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        Date.iso8601(date)
      elsif date.match?(/\A\d{4}-\d{2}-\d{2}T.*(?:Z|[+-]\d{2}:?\d{2})\z/)
        @family.local_date(Time.iso8601(date))
      end
    rescue ArgumentError, TypeError
      nil
    end
end
