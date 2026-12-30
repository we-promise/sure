# The price ranges needed for securities families follow without necessarily
# holding them: benchmarks, watchlist items, and stock plan grants. The nightly import and
# ImportFollowedSecurityPricesJob both read them here, so they ask the provider
# for the same range.
class Security::Price::FollowedWindows
  # Period's longest preset with a fixed length (last_10_years).
  LONGEST_FIXED_PERIOD = 10.years

  def initialize(today:, security_id: nil)
    @today = today
    @security_id = security_id
  end

  # { security_id => Window }, spanning the earliest start any of its followers
  # needs.
  def to_h
    followed = followed_ids_by_family

    Family.where(id: followed.keys).find_each.with_object({}) do |family, windows|
      window = Security::Price::ImportWindows::Window.new(start_date: start_date_for(family), end_date: today)

      followed.fetch(family.id).each do |id|
        windows[id] = window.merge(windows[id])
      end
    end
  end

  private
    attr_reader :today, :security_id

    def followed_ids_by_family
      [ FamilyBenchmark, WatchlistItem, EquityGrant.joins(:account).where.not(security_id: nil) ]
        .flat_map { |followers| (security_id ? followers.where(security_id: security_id) : followers).pluck(:family_id, :security_id) }
        .uniq
        .group_by(&:first)
        .transform_values { |rows| rows.map(&:last) }
    end

    # The day before the earliest start a period preset gives this family: the
    # fixed ten years, or All Time, which reaches further back for a family with
    # older entries (see Period's "all_time"). A return over a period is
    # measured from the close on the day before it starts. Jobs run on the UTC
    # date and Period on the family's, which can still be the day before, so the
    # ten years are counted from there.
    def start_date_for(family)
      first_activity = family.earliest_activity_date
      all_time_start = first_activity ? first_activity - 1.month : family.oldest_entry_date

      [ today.yesterday - LONGEST_FIXED_PERIOD, all_time_start ].min - 1.day
    end
end
