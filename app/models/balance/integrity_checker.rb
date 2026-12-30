# Read-only diagnostic pass over an account's Valuation waypoints
# (opening_anchor, reconciliation, current_anchor). Does NOT run as part of
# the existing calculators — Balance::ReverseCalculator intentionally resets
# the balance to the bank-reported value at every reconciliation waypoint,
# neutralizing any drift from missing/duplicated transactions without
# recording the difference anywhere. This class is the only place in the
# system that surfaces that drift; the account page shows it as a status.
#
# Known limitation: it needs 2+ Valuation waypoints to say anything at all.
# Several linked providers (e.g. SimpleFin, Up, Fio, Monobank, Wise, Brex,
# Mercury) update `accounts.balance` directly in their processors instead of
# rotating an anchor via Account#set_current_balance, so their accounts never
# accumulate waypoints and are never flagged: no coverage yet, not a false
# positive.
class Balance::IntegrityChecker
  TOLERANCE = 0.01.to_d
  # A gap must persist longer than this before it's surfaced. Some banks take
  # weekend card payments off the reported balance at once but book them,
  # dated, only on Tuesday: Saturday to Tuesday, or Friday to Tuesday over a
  # long weekend, is timing, not a missing transaction.
  MIN_DAYS_OPEN = 4
  MAX_SUBSET_FLOWS = 10 # same-day amounts listed as subsets (2^10 sums at most)

  Waypoint = Data.define(:date, :value, :kind, :created_on) do
    def initialize(date:, value:, kind:, created_on: date)
      super
    end
  end

  # anchor_waypoint:     last waypoint where the ledger matched the reported balance
  # first_open_waypoint: the first waypoint AFTER the anchor where it stopped
  #                      matching — the date the discrepancy actually arose
  # latest_waypoint:     the most recent waypoint checked — defines current magnitude
  Gap = Data.define(:anchor_waypoint, :first_open_waypoint, :latest_waypoint, :implied_value, :actual_value, :difference)

  ACCOUNT_TYPES = %w[Depository CreditCard].freeze

  # The open gap to show for this account, or nil. Only linked bank and card
  # accounts are checked: on a manual account a mismatch between balance and
  # transactions is the user's own choice, not a data error. Accounts with
  # entries in another currency are left out too, since exchange rates would
  # be a second source of drift next to the gap itself.
  def self.open_gap_for(account)
    return unless account.linked? && account.accountable_type.in?(ACCOUNT_TYPES)
    # Posted entries still affect the balance when excluded from reports.
    # Only active holds can contribute to the timing range.
    entries = account.entries
    return if entries.excluding_pending.or(entries.where(excluded: false)).where.not(currency: account.currency).exists?

    new(account).latest_flagged_gap
  end

  def initialize(account, tolerance: TOLERANCE, min_days_open: MIN_DAYS_OPEN)
    @account = account
    @tolerance = tolerance
    @min_days_open = min_days_open
  end

  # Can contain MULTIPLE entries per ongoing gap (one per waypoint while it
  # stays open) — not "one Gap per episode". latest_flagged_gap is what the
  # account page actually calls (via open_gap_for).
  def flagged_gaps
    # A quiet first snapshot can still include a payment booked a few
    # days later. Keep it provisional through the settlement window.
    wps = waypoints.drop_while { |wp| !exact_snapshot?(wp) }
    return [] if wps.size < 2

    gaps = []
    anchor = wps.first
    settlement_end = anchor.date + MIN_DAYS_OPEN if linked?
    first_open_waypoint = nil
    open_residual = nil
    # Accumulated net flow since `anchor`, built up one (small, non-overlapping)
    # interval per iteration instead of re-summing the whole anchor..b range on
    # every step — while a gap stays open across many waypoints, that rescan
    # would otherwise cost O(waypoints) per waypoint.
    accumulated_flow = 0.to_d

    wps.each_cons(2) do |a, b|
      accumulated_flow += net_flow_between(a.date, b.date)
      implied = anchor.value + accumulated_flow
      # Residual is cumulative since the last point everything matched, not a
      # per-pair delta.
      residual = b.value - implied

      # Only the first balance lacks a prior snapshot for comparison. If a
      # posting explains its apparent gap, wait for a quiet anchor instead
      # of counting the same purchase against the balance twice.
      settling = settlement_end && opening_settlement?(anchor, b, residual, settlement_end)
      next if settling && !exact_snapshot?(b)

      if (settling || residual.abs <= tolerance) && exact_snapshot?(b)
        # A quiet snapshot settles postings so far, but another purchase
        # reflected in the first balance may still post before the deadline.
        settlement_end = nil if settlement_end && b.date >= settlement_end
        anchor = b
        first_open_waypoint = nil
        open_residual = nil
        accumulated_flow = 0.to_d
        next
      end

      previous = open_residual
      if exact_snapshot?(b)
        open_residual = residual
      elsif first_open_waypoint
        # A busy day can keep, change or close an open gap (see busy_day_gap).
        gap = busy_day_gap(b, residual, open_residual)
        if gap == :closed
          first_open_waypoint = nil
          open_residual = nil
          next
        end
        open_residual = gap
      elsif same_day_timing?(b, residual)
        # A busy day's snapshot that the day's own activity can explain never
        # opens an episode, and the anchor stays, so a gap smaller than the
        # day's activity still shows on the next exact snapshot.
        next
      else
        # Only the part beyond the timing range is certain on a busy day.
        open_residual = beyond_timing(b, residual)
      end

      settlement_end = nil
      if previous.nil? || previous.positive? != open_residual.positive?
        first_open_waypoint = first_observation(a, b)
      end
      next unless (b.date - first_open_waypoint.date).to_i > min_days_open

      gaps << Gap.new(
        anchor_waypoint: anchor,
        first_open_waypoint: first_open_waypoint,
        latest_waypoint: b,
        implied_value: implied,
        actual_value: b.value,
        difference: open_residual
      )
    end

    gaps
  end

  # Only returns a Gap if the discrepancy is still open as of the most recent
  # waypoint. flagged_gaps keeps historical entries from episodes that have
  # since resolved — comparing against the true last waypoint is what makes
  # "already fixed" actually mean "already fixed" instead of resurfacing
  # forever.
  def latest_flagged_gap
    gaps = flagged_gaps
    return nil if gaps.empty?

    # gaps is built in wps traversal order, so the last entry is always the
    # most recent one — no need to re-derive that via max_by. Comparing the
    # whole Waypoint (not just its date) against the true last waypoint also
    # keeps this correct if two waypoints ever land on the same date (no DB
    # constraint enforces the model-level date-uniqueness validation, so a
    # concurrent write is a theoretical race, not an impossibility).
    last = gaps.last
    return nil unless last.latest_waypoint == waypoints.last
    last
  end

  private
    attr_reader :account, :tolerance, :min_days_open

    # account.valuations (has_many :valuations, through: :entries, source:
    # :entryable) returns bare Valuation records, but the valuations table
    # only has id/kind/timestamps — date/amount live on entries. Query
    # through Entry instead, joined to valuations only for the kind filter.
    #
    # Memoized: both flagged_gaps and latest_flagged_gap read this, and this
    # object is instantiated fresh per account for each page render, so
    # there's no staleness concern within its lifetime.
    def waypoints
      @waypoints ||= account.entries
        .where(entryable_type: "Valuation")
        .preload(:entryable) # avoids one query per waypoint for e.entryable.kind below
        .joins("INNER JOIN valuations ON valuations.id = entries.entryable_id")
        .where(valuations: { kind: waypoint_kinds })
        .order(:date, :created_at, :id)
        .map { |e| Waypoint.new(date: e.date, value: e.amount, kind: e.entryable.kind, created_on: e.created_at.to_date) }
    end

    # An explained sync can move the same anchor forward in place. Its
    # creation date survives even when it later becomes a reconciliation.
    # Only use it to age the gap, never to change the ledger interval or
    # backdate a warning past a more recent reading.
    def first_observation(previous, current)
      return current unless linked? && Rails.configuration.x.balance.reuse_explained_anchor
      return current unless previous.date < current.created_on && current.created_on < current.date

      current.with(date: current.created_on)
    end

    # The opening balance may already reflect a subset of the next few
    # days' postings. Only consider amounts actually booked by this snapshot.
    def opening_settlement?(anchor, waypoint, residual, settlement_end)
      return false if residual.abs <= tolerance

      through = [ waypoint.date, settlement_end ].min
      amounts = ((anchor.date + 1)..through).flat_map { |date| late_bookings(date) }
      sums = subset_sums(amounts)
      return sums.any? { |sum| (residual - sum).abs <= tolerance } if sums

      lowest, highest = flow_bounds(amounts)
      residual.between?(lowest - tolerance, highest + tolerance)
    end

    # A linked account's reconciliation and current anchor hold the balance
    # the provider reported at that day's sync, not at the end of the day:
    # transactions dated that day but booked after the sync are in the ledger
    # and not in the snapshot, and pending ones may be in the snapshot but not
    # in the ledger. Which ones is unknown, so a snapshot is only exact on a
    # day without bookings or outstanding authorizations. On a busy day the residual can be anything
    # from "every late or pending amount lowered the balance" to "every one
    # raised it". Manual valuations are end-of-day values.
    #
    # Transactions dated earlier but imported after a snapshot are no
    # concern: the import and the snapshot come from the same sync, so they
    # leave the most recent waypoint consistent.
    def exact_snapshot?(waypoint)
      !linked? || timing_flows(waypoint.date).empty?
    end

    def same_day_timing?(waypoint, residual)
      return false unless linked?

      lowest, highest = timing_range(waypoint)
      residual.between?(lowest - tolerance, highest + tolerance)
    end

    def timing_range(waypoint)
      flow_bounds(timing_flows(waypoint.date))
    end

    def flow_bounds(flows)
      [ flows.select(&:negative?).sum, flows.select(&:positive?).sum ]
    end

    # A busy day's snapshot can miss any subset of the day's bookings and
    # pending amounts, so the gap it shows is the residual minus one of their
    # subset sums. If the open gap is among those candidates, it stands. If
    # not, the gap changed: a candidate of zero means it closed, otherwise the
    # smallest candidate is the least the day proves. With more amounts than
    # MAX_SUBSET_FLOWS the subsets are too many to list, and only the outer
    # bounds of the timing range are used.
    def busy_day_gap(waypoint, residual, open_residual)
      sums = subset_sums(timing_flows(waypoint.date))
      if sums.nil?
        lowest, highest = timing_range(waypoint)
        minimum = residual - highest
        maximum = residual - lowest
        return open_residual if open_residual.between?(minimum - tolerance, maximum + tolerance)
        return :closed if minimum <= tolerance && maximum >= -tolerance

        return open_residual.clamp(minimum, maximum)
      end

      candidates = sums.map { |sum| residual - sum }
      return open_residual if candidates.any? { |gap| (gap - open_residual).abs <= tolerance }
      return :closed if candidates.any? { |gap| gap.abs <= tolerance }

      candidates.min_by(&:abs)
    end

    def subset_sums(flows)
      return nil if flows.size > MAX_SUBSET_FLOWS

      flows.reduce(Set[0.to_d]) { |sums, flow| sums | sums.map { |sum| sum + flow } }
    end

    # The part of a busy day's residual that its activity cannot explain.
    def beyond_timing(waypoint, residual)
      lowest, highest = timing_range(waypoint)
      residual.positive? ? residual - highest : residual - lowest
    end

    # Each amount's possible effect on the residual: a posted transaction
    # booked after the sync is missing from the snapshot (minus its flow), a
    # pending one may be in the snapshot but not in the ledger (plus its
    # flow). Signed like net_flow_between.
    def late_bookings(date)
      sync_cache.get_entries(date).select(&:transaction?).map { |e| -flow(e.amount) }
    end

    # A pending hold can reduce the available balance at every subsequent
    # sync until it posts. Never apply it to a snapshot before its date.
    def timing_flows(date)
      @timing_flows ||= {}
      @timing_flows[date] ||= late_bookings(date) + pending_flows.filter_map { |day, amount| amount if day <= date }
    end

    def pending_flows
      # Reconciliation can exclude a duplicate without clearing its pending flag.
      @pending_flows ||= account.entries.pending.where(excluded: false).pluck(:date, :amount).map do |day, amount|
        [ day, flow(amount) ]
      end
    end

    def flow(amount)
      account.asset? ? -amount : amount
    end

    def linked?
      return @linked if defined?(@linked)
      @linked = account.linked?
    end

    # A linked account's opening anchor is a placeholder, not a reported
    # balance: Account.create_and_sync writes the balance at link time, dated
    # before the imported history, and Balance::ReverseCalculator bridges it
    # with an opening-boundary adjustment instead of trusting it. Walking from
    # it would turn the whole imported history into a permanent "gap", so for
    # linked accounts the walk starts at the first provider-reported balance.
    def waypoint_kinds
      linked? ? %w[reconciliation current_anchor] : %w[opening_anchor reconciliation current_anchor]
    end

    # from_date is exclusive (flows *after* the anchor date), to_date inclusive.
    def net_flow_between(from_date, to_date)
      raw_sum = ((from_date + 1)..to_date).sum { |d| sync_cache.get_entries(d).select(&:transaction?).sum(&:amount) }
      account.asset? ? -raw_sum : raw_sum
    end

    def sync_cache
      @sync_cache ||= Balance::SyncCache.new(account, report_missing_rates: false)
    end
end
