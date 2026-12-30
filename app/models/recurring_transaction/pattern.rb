# Payments that follow a schedule, and how well they follow it. Describes one bill or income that
# PatternFinder found.
#
# `strays` is how many of the payee's other payments belong to no pattern at all.
class RecurringTransaction::Pattern < Data.define(:frequency, :schedule, :slots, :strays)
  # An expected date and the payment that belongs to it, or nil when it was missed.
  Slot = Data.define(:due_on, :payment) do
    def paid? = !payment.nil?
    def days_off = (payment.date - due_on).to_i

    # On the day it was due, or on the workday before or after when that was a weekend.
    def on_the_day?
      return true if days_off.zero?

      due_on.on_weekend? && [ due_on.prev_occurring(:friday), due_on.next_occurring(:monday) ].include?(payment.date)
    end
  end

  # Weekends and holidays move a payment by up to this many days. Later than that is late.
  ON_TIME = (-2..3)

  # How far a pattern may be off, as a share. Up to the first number it is fine, up to the second
  # it is a doubt, and beyond that it is no pattern.
  LIMITS = {
    missed: [ 0.2, 0.35 ], # of the expected dates
    late: [ 0.25, 0.35 ],  # of the payments
    price: [ 1.0, 2.0 ]    # largest distance from the average amount
  }.freeze

  SIMILAR_PRICE = RecurringTransaction::Identifier::DEFAULT_TOLERANCE_PCT / 100

  # Fewer payments than this can line up by chance when there are many to pick from.
  RELIABLE_PAYMENTS = 4
  MIN_VARYING_PAYMENTS = 5

  # When the price varies, this share of the payments has to be on the very day.
  VARYING_ON_THE_DAY = 0.75

  # A price this many times higher or lower than the ones before could be something else. It has to
  # be paid a few times before it counts as the new price.
  PRICE_JUMP = 1.5
  MIN_PAYMENTS_AFTER_JUMP = 3

  def initialize(frequency:, schedule:, slots:, strays: 0)
    super
  end

  def payments
    slots.filter_map(&:payment)
  end

  # The current price.
  def amount
    payments.last.amount
  end

  # fixed: always the same. stepped: the price changed at most once a year. varying: the rest.
  def amount_type
    changes = payments.each_cons(2).count { |before, after| before.amount != after.amount }
    return :fixed if changes.zero?

    years = ((payments.last.date - payments.first.date) / 365).ceil
    changes <= years ? :stepped : :varying
  end

  # Why this may not be a bill after all, although it is good enough to ask about.
  #
  # Heating varies more than a monthly bulk shop, so the price can't tell a bill from a habit. The
  # dates can: a bill is charged on its day, people go shopping around it. Without a stable price,
  # the dates have to be exact. So do two payments, which are often half a year apart by chance.
  def doubts
    found = LIMITS.filter_map { |name, (fine, _)| name if share(name) > fine }
    found << :inexact_dates if on_the_day_share < min_on_the_day_share
    found << :new_price if price_jumped?
    found << :few_payments if strays.positive? && payments.size < RELIABLE_PAYMENTS
    found
  end

  def clear?
    doubts.empty?
  end

  # Whether there is enough to go on. Two payments have to agree in everything.
  def plausible?
    return false if payments.size < min_payments
    return false if LIMITS.any? { |name, (_, most)| share(name) > most }
    return false if varying_price? && late_count > 1
    return false if payments.size == 2 && !(similar_price? && punctual? && slots.all?(&:paid?))

    doubts.size <= 1
  end

  def punctual?
    late_count.zero?
  end

  # The higher, the better: more payments explained first, then closer to the expected dates. A due
  # day that explains the payments moved off weekends beats one that doesn't.
  def rank
    days_off = paid_slots.map { |slot| slot.days_off.abs }
    [ days_off.size, -late_count, paid_slots.count(&:on_the_day?), days_off.count(0), -days_off.sum ]
  end

  private
    def min_payments
      varying_price? ? [ frequency.min_payments, MIN_VARYING_PAYMENTS ].max : frequency.min_payments
    end

    def share(name)
      case name
      when :missed then slots.count { |slot| !slot.paid? }.fdiv(slots.size)
      when :late then late_count.fdiv(payments.size)
      when :price then price_spread
      end
    end

    def paid_slots
      slots.select(&:paid?)
    end

    def late_count
      paid_slots.count { |slot| !ON_TIME.cover?(slot.days_off) }
    end

    def on_the_day_share
      paid_slots.count(&:on_the_day?).fdiv(payments.size)
    end

    def min_on_the_day_share
      return 1 if payments.size == 2

      varying_price? ? VARYING_ON_THE_DAY : 0
    end

    def price_jumped?
      return false unless amount_type == :stepped

      near = payments.count { |payment| payment.amount.abs.between?(amount.abs / PRICE_JUMP, amount.abs * PRICE_JUMP) }
      near < payments.size && near < MIN_PAYMENTS_AFTER_JUMP
    end

    def varying_price?
      amount_type == :varying && !similar_price?
    end

    def similar_price?
      price_spread <= SIMILAR_PRICE
    end

    def price_spread
      amounts = payments.map(&:amount)
      average = amounts.sum / amounts.size
      amounts.map { |amount| ((amount - average) / average).abs }.max
    end
end
