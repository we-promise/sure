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

  # Without each reversal and what it took back: a credit, or a payment's parts
  # in one sum. They are matched together, the whole group considered at once:
  # as many reversals taken back as can be, an exact match of the whole amount
  # before a near one, then the nearest amounts, then the earliest credits.
  # Matching one reversal before looking at the rest can reserve a credit that
  # only another's own match needed, and leave a part and a debit standing as
  # the payment of a third. Those from that day or before go first, since the
  # same amount can be paid again after it. Then, where a provider dates the
  # reversal first, later ones.
  def self.without_reversed(events)
    events - reversed_by(events)
  end
  private_class_method :without_reversed

  # How many reversals one group is matched in one search. Past this the
  # branches, which pair each reversal's choices against every other's, grow
  # faster than the groups of a real statement ever pay for: each is then
  # taken in its own order instead, the way they were read before.
  SEARCH_REVERSALS = 8

  # The events each reversal takes back, ranked as a whole: as many reversals
  # taken back as can be, the credits of that day or before those that came
  # after (the same amount can be paid again after it), the exact sums before
  # near amounts, then the nearest amounts, then the earliest credits. Matching
  # one reversal before looking at the rest can reserve a credit that only
  # another's own match needed, and leave a part and a debit standing as the
  # payment of a third. Each reversal can take one near-enough credit, or the
  # one set of parts that comes to it: where two sets come to it it is a guess
  # which they were, and it takes parts of none.
  def self.reversed_by(events)
    credits = events.select { |event| event.amount.positive? }
    reversals = events.select { |event| event.amount.negative? }
    return [] if reversals.empty?
    return unsearchable_reversals(reversals, credits) if reversals.size > SEARCH_REVERSALS

    order = reversals.sort_by(&:date)
    best = nil
    # One credit and one set per step, ten credits to guess among, twice the
    # date passes: the branches stay small in real groups. The count is a rope
    # for the pathological ones, after which the order is settled as if each
    # reversal read alone.
    budget = 20_000
    search = lambda do |index, free, rank, taken|
      raise StopSearch if (budget -= 1).negative?

      if index == order.size
        best = [ rank, taken ] if best.nil? || (rank <=> best.first) < 0
        next
      end
      next if best && (rank.first - (order.size - index)) > best.first.first

      reversal = order[index]
      choice_sizes(reversal, free).each do |parts, exact_amount, phase, difference|
        next unless parts.all? { |part| free.include?(part) }

        search.call(
          index + 1, free - parts,
          [ rank.first - 1, rank.second + phase, rank.third - (exact_amount ? 1 : 0), rank.fourth + difference, rank.fifth + parts.sum { |part| part.date.jd } ],
          taken + parts + [ reversal ]
        )
      end
      search.call(index + 1, free, rank, taken)
    end
    begin
      search.call(0, credits, [ 0, 0, 0, 0, 0 ], [])
    rescue StopSearch
      return unsearchable_reversals(reversals, credits)
    end
    best ? best.last : []
  end
  private_class_method :reversed_by

  # What this reversal can take back among the credits still free: [ the
  # events, whether the sum came to it exactly, whether its credits are all no
  # later than the reversal, how far it came to it ]. Each credit it comes
  # near, from its own day first; a later credit only where no earlier parts
  # are waiting to be guessed at. The one set of parts that comes to it, its
  # own day first and later ones only where the earlier have nothing to say:
  # two candidate sets say nothing, which they were is a guess, and a guess
  # takes no parts either. A part another reversal needs is not taken over
  # that reversal's own match: two reversals each with a credit beat one of
  # them with a sum of parts, which is what ranking by coverage decides.
  def self.choice_sizes(reversal, free)
    earlier = parts_of(reversal, free) { |credit, rev| credit.date <= rev.date }
    later = earlier.empty? ? parts_of(reversal, free) { true } : []
    sets = earlier.size > 1 ? [] : earlier + (later.size > 1 ? [] : later)
    singles = free.filter_map do |credit|
      next unless could_take?(reversal, credit) && (credit.date <= reversal.date || earlier.empty?)

      difference = (credit.amount + reversal.amount).abs
      [ [ credit ], difference.zero?, credit.date <= reversal.date ? 0 : 1, difference ]
    end
    singles + sets.map { |parts| option(parts, reversal) }
  end
  private_class_method :choice_sizes

  def self.option(parts, reversal)
    sum = parts.sum(BigDecimal(0), &:amount)
    difference = (sum + reversal.amount).abs
    [ parts, (sum + reversal.amount).round(2).zero?, parts.all? { |part| part.date <= reversal.date } ? 0 : 1, difference ]
  end
  private_class_method :option

  StopSearch = Class.new(StandardError)

  # Past the search bound, each reversal is matched on its own, in as little
  # company as that: the sets that are one reversal's only guess first, then
  # the credits among reversals that have none.
  def self.unsearchable_reversals(reversals, credits)
    taken = {}
    reversals.each do |reversal|
      free = credits - taken.values.flatten
      choices = choice_sizes(reversal, free)

      parts, = choices.max_by { |choice_parts, choice_exact, phase, difference| [ -phase, choice_exact ? 1 : 0, -difference, -choice_parts.size ] }
      next if parts.nil? || parts.any? { |part| !free.include?(part) }

      taken[reversal] = parts
    end
    taken.values.flatten + taken.keys
  end
  private_class_method :unsearchable_reversals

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

  # Whether the credits come to the reversal but for rounding. Each amount was
  # rounded to the cent as it was posted, the reversal to none: only the parts
  # carry a rounding, and in a payment of a few cents the 5% margin over it.
  def self.comes_to?(reversal, credits)
    paid = credits.sum(&:amount)
    (paid + reversal.amount).abs <= [ ROUNDING * credits.size, paid * REVERSAL_MARGIN ].min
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
    # Which ending is a run is only known once its whole way back is, so each
    # payment keeps a few ways back, longest first, and the ones that are no
    # run drop out only when the run is chosen.
    RUNS_KEPT = 4

    def run_of(payments)
      CADENCES.product([ 1, payments.size ]).flat_map { |cadence, choices| runs_on(cadence, payments, choices) }
        .min_by { |run| [ -run.payments.size, run.drift ] }
    end

    # Runs that end at neighbouring payments share most of their steps, so the
    # ways back from each payment, newest first, and their drift are found once.
    # Each step is to one of the `choices` payments nearest it.
    def runs_on(cadence, payments, choices)
      back = Hash.new do |found, payment|
        date = payment.date << cadence.months
        ways = payments_near(date, cadence, payments).first(choices).flat_map do |earlier|
          found[earlier].map { |on_run, drift| [ [ payment, *on_run ], drift + days_apart(earlier.date, date) ] }
        end
        found[payment] = ways.sort_by { |on_run, drift| [ -on_run.size, drift ] }.first(RUNS_KEPT)
          .yield_self { |ways| ways.empty? ? [ [ [ payment ], 0 ] ] : ways }
      end.compare_by_identity

      payments.flat_map { |last| back[last].filter_map { |on_run, drift| run_ending(cadence, payments, on_run, drift) } }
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
