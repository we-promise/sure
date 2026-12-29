# Issue #3441 first-pass scope item 5: duplicate or overlapping imported data.
# Flags import-created entries that look duplicated: same account, date,
# amount, and normalized name appearing more than once in the window.
class WeeklyCleanup::Detectors::DuplicateImportedEntries < WeeklyCleanup::Detector
  DUPLICATE_WINDOW = 30.days

  def generate
    groups = entries
      .where.not(import_id: nil)
      .where("entries.date >= ? AND entries.date <= ?", today - DUPLICATE_WINDOW.in_days.to_i, today)
      .group(:account_id, :date, :amount, Arel.sql("lower(entries.name)"))
      .having("COUNT(*) > 1")
      .pluck(:account_id, :date, :amount, Arel.sql("lower(entries.name)"), Arel.sql("COUNT(*)"), Arel.sql("(ARRAY_AGG(entries.id))[1]"))

    # One entry of each group, whose name is read as the user may read it
    # (Entry#name_for); the group's name is that name in lower case.
    shown = groups.first(MAX_SAMPLES)
    sample_entries = Entry.where(id: shown.map(&:last)).index_by(&:id)

    samples = shown.map do |account_id, date, _amount, _name, n, entry_id|
      account_name = accounts.detect { |a| a.id == account_id }&.name || "?"
      "#{date} — #{sample_entries[entry_id].name_for(accessible_account_ids).downcase} (#{n}x, #{account_name})"
    end

    finding(
      heading: I18n.t("weekly_cleanup.detectors.duplicate_imported_entries.heading"),
      count: groups.size,
      samples: samples
    )
  end
end
