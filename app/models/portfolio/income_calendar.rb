# When each held security is next expected to pay, inferred from the dates it
# has paid on. Nothing here is announced by a company or a provider: a security
# whose payments follow no cadence has no entry.
#
# Each account is read on its own, since two brokers can credit one dividend
# more than a week apart. A cadence is a run of payments into it, each one step
# (a month, a quarter, half a year or a year) after the last, give or take its
# tolerance. A payment off the run is a special. A run may have one for every
# SPECIALS_PER payments on it, and no more than one among the latest
# SPECIALS_PER payments, so a payer that changed its cadence is not read by the
# old one. A payment since the run's last one that is nearer the expected date
# is the expected one, come early: nothing more is due from that run.
#
# A security then has one entry: the soonest date any account expects, and the
# last payments of the accounts that expect one within the tolerance of it. An
# account with too few payments for a cadence, or whose next one is too late to be
# expected, counts too, when its last one came within the tolerance of the
# soonest account's: the two were one dividend.
class Portfolio::IncomeCalendar
  # Yearly and half-yearly dates follow the results announcement, which moves
  # by weeks. A yearly run needs three payments and not four because the fourth
  # would take more than three years to appear.
  Cadence = Data.define(:key, :months, :tolerance_days, :min_payments)
  CADENCES = [
    Cadence.new(key: :monthly, months: 1, tolerance_days: 7, min_payments: 4),
    Cadence.new(key: :quarterly, months: 3, tolerance_days: 14, min_payments: 4),
    Cadence.new(key: :half_yearly, months: 6, tolerance_days: 21, min_payments: 4),
    Cadence.new(key: :annual, months: 12, tolerance_days: 21, min_payments: 3)
  ].freeze

  SPECIALS_PER = 4

  # Tax withheld from a dividend is an entry of its own and can post a few days
  # after it. Entries this close are one payment.
  SAME_PAYMENT_DAYS = 5

  # How far a reversal may be from the payment it takes back, as a share of it:
  # the two can be converted at different days' rates. Tax takes far less.
  REVERSAL_MARGIN = BigDecimal("0.05")

  # How far each amount can be from what it was before rounding to the cent.
  ROUNDING = BigDecimal("0.005")

  # More credits than this around one reversal are not searched for the parts it
  # took back: the sets to try double with each.
  MAX_PARTS = 10

  # `credits` are the events it was paid in, oldest first: more than one when it
  # came in parts.
  Payment = Data.define(:credits, :amount) do
    def date = credits.first.date
    def last_date = credits.last.date
  end

  Run = Data.define(:cadence, :payments, :drift) do
    def last = payments.first
    def next_date = last.date >> cadence.months
    def latest_date = next_date + cadence.tolerance_days
  end

  # `date` can be up to the cadence's tolerance before `as_of`: expected by
  # now and not on record yet. `amount` is what was last paid, not a forecast.
  Upcoming = Data.define(:security, :date, :amount, :cadence, :payments)

  # The first day of the history a yearly run needs: its payments, with the
  # last overdue by the whole tolerance and every step early by as much.
  def self.history_start(as_of)
    yearly = CADENCES.max_by(&:months)
    last = (as_of - yearly.tolerance_days) << yearly.months
    # One step at a time, since a leap day between two of them moves the date.
    (yearly.min_payments - 1).times.reduce(last) { |date, _| (date << yearly.months) - yearly.tolerance_days }
  end

  # The payments into one account, oldest first, that its events add up to. A
  # group that nets to nothing or less, a payment and its reversal, is not one.
  # Grouped again without the reversed entries, which can be all that joined two
  # payments. A debit they joined to a payment stays with it.
  def self.payments_from(events)
    close_together(events).flat_map { |group|
      close_together(without_reversed(group)).slice_when { |_, later| later.any? { |event| event.amount.positive? } }.map(&:flatten)
    }.filter_map do |kept|
      credits = kept.select { |event| event.amount.positive? }
      net = kept.sum(BigDecimal(0), &:amount)
      # What is left when a payment was taken back after tax, or in one sum
      # for several parts, is no payment either.
      Payment.new(credits: credits, amount: net) if net > credits.sum(BigDecimal(0), &:amount) * REVERSAL_MARGIN
    end
  end

  # The credits into one account that no reversal took back afterwards. For
  # events that name no security: they can be of several, so a debit that does
  # not match a credit says nothing about it.
  def self.credits_kept(events)
    close_together(events).flat_map { |group| group - taken_back(group) { |credit, reversal| credit.date <= reversal.date } }
      .select { |event| event.amount.positive? }
  end

  def self.close_together(events)
    events.sort_by(&:date).chunk_while { |earlier, later| (later.date - earlier.date).to_i <= SAME_PAYMENT_DAYS }
  end
  private_class_method :close_together

  # The events without each reversal and what it took back: a credit, or a
  # payment's parts in one sum. Those from that day or before go first, since the
  # same amount can be paid again after it: parts that come to it, then a credit
  # near it, then parts again among what is left. Then, where a provider dates
  # the reversal first, later ones.
  def self.without_reversed(events)
    before = ->(credit, reversal) { credit.date <= reversal.date }
    left = without_surer_parts(events, &before)
    left = without_reversed_parts(left - taken_back(left, &before), &before)
    left -= taken_back(left) { |_, reversal| parts_of(reversal, left, &before).empty? }
    without_reversed_parts(left) { true }
  end
  private_class_method :without_reversed

  # Without the parts of each reversal, setting aside those that one credit comes
  # to and what they took back, unless another reversal could have taken one of
  # the parts, alone or as a part.
  def self.without_surer_parts(events, &allowed)
    whole = taken_back(events) { |credit, reversal| allowed.call(credit, reversal) && comes_to?(reversal, [ credit ]) }
    (events - whole).select { |event| event.amount.negative? }.reduce(events) do |left, reversal|
      open = left - whole
      sets = parts_of(reversal, open, &allowed)
      next left unless sets.one?

      parts = sets.first
      others = open.select do |event|
        event.amount.negative? && event != reversal && parts.any? { |part| (event.date - part.date).abs <= SAME_PAYMENT_DAYS }
      end
      spoken_for = others.any? do |other|
        parts.any? { |part| could_take?(other, part) } || parts_of(other, open) { true }.flatten.intersect?(parts)
      end
      spoken_for ? left : left - parts - [ reversal ]
    end
  end
  private_class_method :without_surer_parts

  # Without the parts, and their reversal, where only one set comes to it. Those
  # that come to it exactly go first, for every reversal.
  def self.without_reversed_parts(events, &allowed)
    [ true, false ].reduce(events) do |remaining, exact|
      remaining.select { |event| event.amount.negative? }.reduce(remaining) do |left, reversal|
        sets = parts_of(reversal, left, exact: exact, &allowed)
        sets.one? ? left - sets.first - [ reversal ] : left
      end
    end
  end
  private_class_method :without_reversed_parts

  # Each set of credits near a reversal, among those the block allows, that
  # comes to it: exactly, or if none does, but for rounding. Within a margin,
  # credits that have nothing to do with it often would.
  def self.parts_of(reversal, events, exact: false)
    near = events.select do |event|
      event.amount.positive? && (event.date - reversal.date).abs <= SAME_PAYMENT_DAYS && yield(event, reversal)
    end
    return [] if near.size > MAX_PARTS

    sets = (2..near.size).flat_map { |size| near.combination(size).to_a }.select { |parts| comes_to?(reversal, parts) }
    exactly = sets.select { |parts| (parts.sum(&:amount) + reversal.amount).round(2).zero? }
    exact || exactly.any? ? exactly : sets
  end
  private_class_method :parts_of

  # Whether the credits come to the reversal but for rounding, which in a payment
  # of a few cents can be more than a reversal differs by.
  def self.comes_to?(reversal, credits)
    paid = credits.sum(&:amount)
    (paid + reversal.amount).abs <= [ ROUNDING * (credits.size + 1), paid * REVERSAL_MARGIN ].min
  end
  private_class_method :comes_to?

  # Whether a credit is near enough to a reversal, in days and in amount, to be
  # what it took back. A group can go on for weeks, one entry close to the next.
  def self.could_take?(reversal, credit)
    credit.amount.positive? && (reversal.date - credit.date).abs <= SAME_PAYMENT_DAYS &&
      (credit.amount + reversal.amount).abs <= credit.amount * REVERSAL_MARGIN
  end
  private_class_method :could_take?

  # The reversals and credits that go together among those the block allows: as
  # many as can be, then the nearest amounts, then the earliest credits. One
  # reversal is added at a time, by the cheapest route to a free credit. A route
  # can have a reversal give up its credit and take another.
  def self.taken_back(events)
    credits = events.select { |event| event.amount.positive? }
    reversals = events.select { |event| event.amount.negative? }
    costs = reversals.index_with do |reversal|
      credits.filter_map do |credit|
        [ credit, [ (credit.amount + reversal.amount).abs, credit.date.jd ] ] if could_take?(reversal, credit) && yield(credit, reversal)
      end.to_h
    end

    taken = {} # credit => the reversal that took it back
    loop do
      # Each as [ cost so far, pairs that lead to it ].
      routes = (reversals - taken.values).index_with { [ [ 0, 0 ], [] ] }
      reached = {}
      waiting = routes.keys
      while (reversal = waiting.shift)
        so_far, pairs = routes[reversal]
        costs[reversal].each do |credit, cost|
          total = so_far.zip(cost).map(&:sum)
          next if reached.key?(credit) && (reached[credit].first <=> total) <= 0

          reached[credit] = [ total, pairs + [ [ credit, reversal ] ] ]
          next unless (holder = taken[credit])

          routes[holder] = [ total.zip(costs[holder][credit]).map { |sum, given_up| sum - given_up }, reached[credit].last ]
          waiting << holder
        end
      end

      free = reached.except(*taken.keys).values
      break if free.empty?

      free.min_by(&:first).last.each { |credit, reversal| taken[credit] = reversal }
    end

    taken.to_a.flatten
  end
  private_class_method :taken_back

  # `rows` are Portfolio::IncomeBySecurity rows over the history, and
  # `positions` the [account id, security id] pairs held at `as_of`.
  def initialize(rows:, positions:, as_of:)
    @rows = rows
    @positions = positions.map { |pair| pair.map(&:to_s) }.to_set
    @as_of = as_of
  end

  # Soonest first, one entry a security.
  def upcoming
    @upcoming ||= @rows.filter_map { |row| upcoming_for(row) }
      .sort_by { |entry| [ entry.date, entry.security.ticker.to_s ] }
  end

  private
    def upcoming_for(row)
      held = row.events.group_by(&:account_id).select { |account_id, _| @positions.include?([ account_id.to_s, row.security.id.to_s ]) }
      without_run, with_run = held.values.map { |events| self.class.payments_from(events) }.map { |payments| [ payments, run_of(payments) ] }.partition { |_, run| run.nil? }
      runs = with_run.map(&:last)
      soonest = runs.min_by { |run| [ run.next_date, -run.payments.size ] }
      return nil if soonest.nil?

      due = runs.select { |run| run.next_date <= soonest.latest_date }.map(&:last)
      due += without_run.filter_map { |payments, _| payments.last }
                        .select { |payment| days_apart(payment.date, soonest.last.date) <= soonest.cadence.tolerance_days }

      Upcoming.new(
        security: row.security, date: soonest.next_date, amount: due.sum(BigDecimal(0), &:amount),
        cadence: soonest.cadence.key, payments: soonest.payments.size
      )
    end

    # Drift settles a special paid within tolerance of the real payment. A step
    # back can go to the payment nearest it, or to whichever near it makes the
    # longest run: a special can be nearer than the regular payment and lead
    # nowhere, and the longest can pass over too many payments to be a run.
    def run_of(payments)
      CADENCES.product([ 1, payments.size ]).flat_map { |cadence, choices| runs_on(cadence, payments, choices) }
        .min_by { |run| [ -run.payments.size, run.drift ] }
    end

    # Runs that end at neighbouring payments share most of their steps, so the
    # way back from each payment, newest first, and its drift are found once.
    # Each step is to one of the `choices` payments nearest it.
    def runs_on(cadence, payments, choices)
      back = Hash.new do |found, payment|
        date = payment.date << cadence.months
        ways = payments_near(date, cadence, payments).first(choices).map do |earlier|
          on_run, drift = found[earlier]
          [ [ payment, *on_run ], drift + days_apart(earlier.date, date) ]
        end
        found[payment] = ways.min_by { |on_run, drift| [ -on_run.size, drift ] } || [ [ payment ], 0 ]
      end.compare_by_identity

      payments.filter_map { |last| run_ending(cadence, payments, *back[last]) }
    end

    # The run of these payments, or nil when they are not one, or when its next
    # payment came early or is so late that the payer has stopped.
    def run_ending(cadence, payments, on_run, drift)
      run = Run.new(cadence: cadence, payments: on_run, drift: drift)
      run if run.latest_date >= @as_of && on_run.size >= cadence.min_payments && specials_allowed?(on_run, payments) && !paid_early?(run, payments)
    end

    # Payments up to the run's last one are always nearer to that.
    def paid_early?(run, payments)
      payments.any? { |payment| days_apart(payment.date, run.next_date) < days_apart(payment.date, run.last.date) }
    end

    def specials_allowed?(on_run, payments)
      specials = payments.select { |payment| payment.date >= on_run.last.date } - on_run

      specials.size * SPECIALS_PER <= on_run.size && (payments.last(SPECIALS_PER) & specials).size <= 1
    end

    # The payments within the tolerance of `date`, nearest first, and the earlier
    # of two as near. `payments` are in date order, and `date` is a step back from
    # one of them, so there is always one on or after it.
    def payments_near(date, cadence, payments)
      first = payments.bsearch_index { |payment| payment.date >= date - cadence.tolerance_days }
      payments[first..].take_while { |payment| payment.date <= date + cadence.tolerance_days }
        .sort_by { |payment| [ days_apart(payment.date, date), payment.date ] }
    end

    def days_apart(one, other)
      (one - other).to_i.abs
    end
end
