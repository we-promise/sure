# Finds the bills in one payee's payments. The payments have to share account, currency and
# direction. Income is negative, as in Entry.
#
# It looks for the simplest explanation first: all payments are one bill, whatever it costs. If
# they aren't, payments of the same price are looked at on their own, then those of a similar
# price. A price only counts when its patterns explain nearly all payments at that price. That is
# what tells a subscription from a haircut that always costs the same.
class RecurringTransaction::PatternFinder
  Pattern = RecurringTransaction::Pattern
  Frequency = RecurringTransaction::Frequency

  Payment = Data.define(:id, :date, :amount)

  # How many days after the due date a payment still belongs to it.
  LATEST = 7

  # Missing this many payments in a row ends a bill. What comes after is a new start.
  MISSED_TO_END = 3

  EXPLAINED_SHARE = 0.9

  # A pattern this long stands on its own, so it doesn't matter what was paid before it started.
  LONG_RUN = 6

  # Two contracts at the same price happen. More patterns than that would fit any frequent purchase.
  MAX_PATTERNS_PER_PRICE = 2

  # Payments of zero, like a free trial month, say nothing about the price and are left out.
  def initialize(payments, as_of: Date.current)
    @payments = payments.reject { |payment| payment.amount.zero? }.sort_by(&:date)
    @as_of = as_of
  end

  def patterns
    found = patterns_in(@payments)
    found += by_price(unexplained(found)).flat_map { |group| patterns_in(group) }
    found += by_similar_price(unexplained(found)).flat_map { |group| patterns_in(group) }

    strays = unexplained(found).size
    found.map { |pattern| pattern.with(strays: strays) }.select(&:plausible?)
  end

  private
    def unexplained(found)
      @payments - found.flat_map(&:payments)
    end

    def by_price(payments)
      payments.group_by(&:amount).values
    end

    # Compared with the group's average and not with the next price, so that many small steps
    # don't end up in one group. Picking similar prices out of many payments soon finds a few that
    # line up, so it takes as many as for a varying price.
    def by_similar_price(payments)
      groups = payments.sort_by { |payment| payment.amount.abs }.each_with_object([]) do |payment, all|
        if all.any? && similar_price?(all.last, payment)
          all.last << payment
        else
          all << [ payment ]
        end
      end

      groups.select { |group| group.size >= Pattern::MIN_VARYING_PAYMENTS }.map { |group| group.sort_by(&:date) }
    end

    def similar_price?(group, payment)
      average = group.sum(&:amount) / group.size
      (payment.amount - average).abs <= average.abs * Pattern::SIMILAR_PRICE
    end

    # The patterns that explain the group together, or none.
    def patterns_in(group)
      first = best_pattern(group)
      return [] unless first
      return [ first ] if explained?(group, [ first ])
      return [] unless same_price_bills?(group)

      contracts = [ first, best_pattern(group - first.payments) ].compact
      two_contracts?(contracts) && explained?(group, contracts) ? contracts : []
    end

    # The same pay twice a month is one semimonthly pay and not two monthly ones.
    def same_price_bills?(group)
      group.first.amount.positive? && group.map(&:amount).uniq.one?
    end

    # A biweekly bill looks like two monthly ones at first. By the fourth payment it has moved too
    # far from their dates.
    def two_contracts?(patterns)
      patterns.size == 2 && patterns.all? { |pattern| pattern.punctual? && pattern.payments.size >= Pattern::RELIABLE_PAYMENTS }
    end

    def explained?(group, patterns)
      if patterns.all? { |pattern| pattern.payments.size >= LONG_RUN }
        started_on = patterns.map { |pattern| pattern.payments.first.date }.min
        group = group.select { |payment| payment.date >= started_on }
      end

      patterns.sum { |pattern| pattern.payments.size } >= group.size * EXPLAINED_SHARE
    end

    def best_pattern(payments)
      by_date = payments.group_by(&:date)

      Frequency::ALL
        .select { |frequency| worth_trying?(frequency, payments) }
        .flat_map { |frequency| schedules(frequency, payments).filter_map { |schedule| fit(frequency, schedule, by_date) } }
        .select(&:plausible?)
        .max_by(&:rank)
    end

    # Saves the search when there are too few payments, or more than the frequency could explain.
    def worth_trying?(frequency, payments)
      return false if payments.size < frequency.min_payments

      most_dates = (@as_of - payments.first.date).fdiv(28 * frequency.months).ceil + 1
      payments.size * EXPLAINED_SHARE <= most_dates * MAX_PATTERNS_PER_PRICE
    end

    # Every schedule on which at least one of the payments came exactly on time.
    def schedules(frequency, payments)
      payments.map(&:date)
              .uniq { |date| [ date.day, (date.year * 12 + date.month) % frequency.months ] }
              .map { |date| frequency.schedule(due_day: date.day, anchor_date: date) }
    end

    def fit(frequency, schedule, by_date)
      due_dates = schedule.occurrences_between(by_date.keys.first - LATEST, @as_of - Pattern::ON_TIME.begin)
      slots = latest_run(due_dates.map { |due_on| slot(due_on, by_date) })
      return if slots.empty?

      pattern = Pattern.new(frequency: frequency, schedule: schedule, slots: slots)
      pattern if frequency.running?(pattern.payments.last.date, as_of: @as_of)
    end

    # The dates are at least 28 days apart, so a payment can't belong to two of them.
    def slot(due_on, by_date)
      days = (due_on + Pattern::ON_TIME.begin)..(due_on + LATEST)
      paid_on = days.select { |date| by_date.key?(date) }.min_by { |date| (date - due_on).abs }
      Pattern::Slot.new(due_on: due_on, payment: by_date[paid_on]&.first)
    end

    # From the first payment after the last long gap up to today. A date whose payment may still
    # come isn't missed.
    def latest_run(slots)
      slots = slots.reject { |slot| !slot.paid? && slot.due_on + LATEST >= @as_of }
      gap = slots.each_cons(MISSED_TO_END).to_a.rindex { |run| run.none?(&:paid?) }
      slots = slots.drop(gap + MISSED_TO_END) if gap
      slots.drop_while { |slot| !slot.paid? }
    end
end
