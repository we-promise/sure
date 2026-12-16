# The sync examines its cached bank data once. Keep bank identifiers out of
# readable sync stats, including the evidence needed to revisit missing bookings.
class SyncStats::PostedActivity
  def self.ledger_dates(account_ids)
    dates = Entry.where(account_id: account_ids, entryable_type: "Transaction")
      .excluding_pending.excluding_scheduled.group(:account_id).maximum(:date)
    account_ids.index_with { |id| dates[id] }
  end

  def initialize(provider_accounts, source:, family:, start_date: nil)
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
    missing = unrepresented_bookings(candidates)

    links.to_h do |link|
      id = link.ledger_account_id
      dates = { "link_id" => link.link_id, "provider" => reported[id]&.iso8601 }.compact
      if missing[id].present?
        rows = missing.fetch(id).map { |date, external_id| [ date.iso8601, external_id ] }
        dates["missing"] = rows.map(&:first).max
        dates["missing_evidence"] = evidence_encryptor.encrypt_and_sign(rows, purpose: link.link_id)
      end
      [ id, dates ]
    end
  end

  # Only the current observation can support a warning. A historical provider
  # date is still useful when the latest attempt could not measure activity.
  def prepare_for_display!(stats_by_item, ledger_dates, items:)
    return if ledger_dates.empty? || stats_by_item.empty?

    item_key = "#{@source}_item_id"
    links = @provider_accounts.joins(:account_provider)
      .where(account_providers: { account_id: ledger_dates.keys })
      .select(:id, item_key, :updated_at, "account_providers.id AS link_id", "account_providers.account_id AS ledger_account_id")
    current, missing = links.partition do |link|
      dates = stats_by_item.dig(link[item_key], "posted_activity", link.ledger_account_id)
      dates && dates["link_id"] == link.link_id && dates["provider"].present?
    end
    recheck_missing!(current, stats_by_item, ledger_dates, item_key, items)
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
    def recheck_missing!(links, stats_by_item, ledger_dates, item_key, items)
      gaps = links.filter_map do |link|
        dates = stats_by_item.dig(link[item_key], "posted_activity", link.ledger_account_id)
        [ link, dates ] if dates["missing"]
      end
      return if gaps.empty?

      # Enable Banking stores a calendar date. Lunch Flow stores an instant,
      # which its importer interprets in the family's time zone.
      starts_by_item = items.to_h do |item|
        start = item.sync_start_date
        if start && @source == "lunchflow"
          start = @family.local_date(start)
          # An explicit backfill can include earlier bookings. Reapply the
          # configured cutoff only if the family chose a different day since.
          start = nil if stats_by_item.dig(item.id, "posted_activity_overridden_start_date") == start.iso8601
        end
        [ item.id, start ]
      end
      candidates = gaps.to_h do |link, dates|
        # Start at the later of the chosen import day and the day after the last ledger posting.
        first_day = [ starts_by_item.fetch(link[item_key]), ledger_dates[link.ledger_account_id]&.next_day ].compact.max&.iso8601
        rows = if dates["missing_evidence"] && (!first_day || dates["missing"] >= first_day)
          open_evidence(dates["missing_evidence"], link.link_id).select { |date, _id| !first_day || date >= first_day }
        else
          []
        end
        [ link.ledger_account_id, rows ]
      end
      missing = unrepresented_bookings(candidates)
      gaps.each do |link, dates|
        id = link.ledger_account_id
        stats = stats_by_item.fetch(link[item_key])
        display = dates.except("missing", "missing_evidence")
        display["missing"] = missing[id].map(&:first).max if missing[id].present?
        stats_by_item[link[item_key]] = stats.merge("posted_activity" => stats.fetch("posted_activity").merge(id => display))
      end
    end

    def evidence_encryptor
      @evidence_encryptor ||= ActiveSupport::MessageEncryptor.new(
        Rails.application.key_generator.generate_key("sync_stats/posted_activity", 32), serializer: JSON
      )
    end

    def open_evidence(token, link_id)
      return [] unless token.is_a?(String)

      evidence_encryptor.decrypt_and_verify(token, purpose: link_id) || []
    rescue ActiveSupport::MessageEncryptor::InvalidMessage
      # An unreadable observation, for example after key rotation, cannot prove a gap.
      []
    end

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
      Rails.cache.fetch([ "posted-bank-dates-v2", @source, @family.timezone, version ], expires_in: 1.day) do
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

    def unrepresented_bookings(candidates)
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
        [ account_id, rows.reject { |_date, id| represented[account_id].include?(id) } ]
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
        return if LunchflowEntry::Processor.pending_payload?(row)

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
