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

  # How many ways to add credits up to one reversal are tried before giving up
  # on the parts it took back.
  PARTS_TRIED = 8_192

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

  # How many combinations of reversals and credits still open one search may look
  # at. Past this it grows faster than the groups of a real statement ever pay
  # for, and they are matched in passes instead.
  SEARCH_STATES = 500

  # What one reversal could take back: single credits it comes near, and sets of
  # parts that come to it.
  Choices = Data.define(:reversal, :singles, :sets) do
    def credits = (singles + sets).flat_map(&:parts).uniq
  end

  # `later` when a credit came after the reversal.
  Choice = Data.define(:parts, :exact, :later, :difference)

  # The events each reversal takes back. Reversals that could take none of the
  # same credits say nothing about each other, so each cluster that could is
  # searched on its own. Withheld tax is too small to take anything back.
  def self.reversed_by(events)
    credits = events.select { |event| event.amount.positive? }
    choices = events.select { |event| event.amount.negative? }.sort_by(&:date)
      .map { |reversal| choices_for(reversal, credits) }.reject { |choice| choice.credits.empty? }

    clusters = choices.reduce([]) do |apart, choice|
      joined, others = apart.partition { |cluster| cluster.any? { |other| other.credits.intersect?(choice.credits) } }
      others + [ joined.flatten + [ choice ] ]
    end
    clusters.flat_map { |cluster| reversed_together(cluster, credits & cluster.flat_map(&:credits)) }
  end
  private_class_method :reversed_by

  # One cluster's, ranked as a whole: as many reversals taken back as can be, the
  # credits of that day or before those that came after (the same amount can be
  # paid again after it), the exact sums before near amounts, then the nearest
  # amounts, then the earliest credits. Matching one reversal before looking at
  # the rest can reserve a credit that only another's own match needed, and
  # leave a part and a debit standing as the payment of a third. Any reversal
  # can go next, since what another takes back can leave it one set of parts.
  #
  # What is still open is a number with a bit for each reversal or credit, and
  # the best from there on depends on nothing else.
  def self.reversed_together(cluster, credits)
    bits = credits.each_with_index.to_h { |credit, index| [ credit, 1 << index ] }
    cluster_bits = cluster.each_with_index.to_h { |choices, index| [ choices, 1 << index ] }
    alike = bits.keys.group_by { |credit| [ credit.date, credit.amount ] }.values.map { |same| same.map { |credit| bits[credit] } }
    cluster_alike = cluster.group_by { |choices| [ choices.reversal.date, choices.reversal.amount ] }.values.map { |same| same.map { |choices| cluster_bits[choices] } }
    options = cluster.map do |choices|
      ranked = ->(choice) { [ choice, choice.parts.sum { |part| bits[part] }, [ -1, choice.later ? 1 : 0, choice.exact ? -1 : 0, choice.difference, choice.parts.sum { |part| part.date.jd } ] ] }
      [ cluster_bits[choices], choices.singles.map(&ranked), choices.sets.map(&ranked) ]
    end

    best = Hash.new do |found, (open, free)|
      raise StopSearch if found.size >= SEARCH_STATES

      ways = options.select { |bit, _, _| open.anybits?(bit) }.flat_map do |bit, singles, sets|
        open_choices(singles, sets, free).map do |_, parts, own|
          rank, *left = best[[ first_taken(open ^ bit, cluster_alike), first_taken(free ^ parts, alike) ]]
          [ own.zip(rank).map(&:sum), *left ]
        end
      end
      found[[ open, free ]] = ways.min_by(&:first) || [ [ 0, 0, 0, 0, 0 ], open, free ]
    end
    _, open, free = best[[ cluster_bits.values.sum, bits.values.sum ]]
    credits.reject { |credit| free.anybits?(bits[credit]) } + cluster.reject { |choices| open.anybits?(cluster_bits[choices]) }.map(&:reversal)
  rescue StopSearch
    reversed_in_passes(credits + cluster.map(&:reversal))
  end
  private_class_method :reversed_together

  # Which of several alike was taken makes no difference, so it is always the
  # first of them, and the ways to take as many are looked at once.
  def self.first_taken(open, alike)
    alike.reduce(open) do |left, same|
      next left if same.one?

      (left & ~same.sum) | same.last(same.count { |bit| left.anybits?(bit) }).sum
    end
  end
  private_class_method :first_taken

  StopSearch = Class.new(StandardError)

  def self.choices_for(reversal, credits)
    choice = ->(parts) do
      difference = (parts.sum(BigDecimal(0), &:amount) + reversal.amount).abs
      Choice.new(parts: parts, exact: difference.round(2).zero?, later: parts.any? { |part| part.date > reversal.date }, difference: difference)
    end
    singles = credits.select { |credit| could_take?(reversal, credit) }
    Choices.new(reversal: reversal, singles: singles.map { |credit| choice.call([ credit ]) }, sets: all_sets(reversal, credits).map(&choice))
  end
  private_class_method :choices_for

  # What the reversal can take back of the credits still free: each credit it
  # comes near, and the one set of parts that comes to it. Where two do, which
  # they were is a guess, and it takes parts of neither. Later credits and parts
  # only where no earlier parts come to it.
  def self.open_choices(singles, sets, free)
    sets = sets.select { |_, parts, _| free.allbits?(parts) }
    earlier = surest(sets.reject { |choice, _, _| choice.later })
    parts = earlier.any? ? earlier : surest(sets)
    singles = singles.select { |choice, part, _| free.allbits?(part) && (!choice.later || earlier.empty?) }
    parts.one? ? singles + parts : singles
  end
  private_class_method :open_choices

  # Those that come to it exactly, or if none does, but for rounding.
  def self.surest(sets)
    exact = sets.select { |choice, _, _| choice.exact }
    exact.any? ? exact : sets
  end
  private_class_method :surest

  # Past the search bound: single credits are matched together, then the parts
  # of what is left, first among those of that day or before, then later ones.
  def self.reversed_in_passes(events)
    before = ->(credit, reversal) { credit.date <= reversal.date }
    left = without_reversed_parts(events - taken_back(events, &before), &before)
    left -= taken_back(left) { |_, reversal| parts_of(reversal, left, &before).empty? }
    events - without_reversed_parts(left) { true }
  end
  private_class_method :reversed_in_passes

  # Without the parts, and their reversal, where only one set comes to it. Again
  # until none is left, since one matched can leave another a single set.
  def self.without_reversed_parts(events, &allowed)
    left = events.select { |event| event.amount.negative? }.reduce(events) do |remaining, reversal|
      sets = parts_of(reversal, remaining, &allowed)
      sets.one? ? remaining - sets.first - [ reversal ] : remaining
    end
    left.size == events.size ? left : without_reversed_parts(left, &allowed)
  end
  private_class_method :without_reversed_parts

  # Each set of credits near a reversal, among those the block allows, that
  # comes to it: exactly, or if none does, but for rounding. Within a margin,
  # credits that have nothing to do with it often would.
  def self.parts_of(reversal, events, &allowed)
    sets = sets_near(reversal, events, &allowed)
    exactly = sets.select { |parts| (parts.sum(&:amount) + reversal.amount).round(2).zero? }
    exactly.any? ? exactly : sets
  end
  private_class_method :parts_of

  # Those of that day or before are looked for on their own first, so that many
  # later credits cannot hide them.
  def self.all_sets(reversal, credits)
    sets_near(reversal, credits) { |credit, _| credit.date <= reversal.date } | sets_near(reversal, credits) { true }
  end
  private_class_method :all_sets

  # Largest first, so that what is too much, or can no longer be enough, is
  # dropped early. None when there are too many ways to try: which of them it
  # was would be a guess.
  def self.sets_near(reversal, events)
    near = events.select do |event|
      event.amount.positive? && event.amount <= reversal.amount.abs && (event.date - reversal.date).abs <= SAME_PAYMENT_DAYS && yield(event, reversal)
    end.sort_by { |event| [ -event.amount, event.date ] }
    still = near.reverse.reduce([ 0 ]) { |sums, event| sums + [ sums.last + event.amount ] }.reverse
    slack = ROUNDING * near.size
    sets = []
    waiting = [ [ 0, 0, [] ] ]
    tried = 0
    while (index, paid, parts = waiting.pop)
      return [] if (tried += 1) > PARTS_TRIED

      sets << parts if parts.many? && comes_to?(reversal, parts)
      (index...near.size).each do |following|
        break if paid + still[following] + reversal.amount < -slack

        sum = paid + near[following].amount
        waiting << [ following + 1, sum, parts + [ near[following] ] ] if sum + reversal.amount <= slack
      end
    end
    sets
  end
  private_class_method :sets_near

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
