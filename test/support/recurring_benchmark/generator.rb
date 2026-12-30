# Turns recipes.yaml into payment histories. The same recipe always gives the same histories, and
# a case's histories don't depend on the other cases, so adding one leaves the rest as they are.
#
# The dates are worked out here on purpose, not with RecurringTransaction::Schedule: the
# benchmark must not check the app's date math against itself.
class RecurringBenchmark::Generator
  Payment = Data.define(:date, :amount, :name)

  # What detection should find: a frequency and the price. One amount per payment.
  Series = Data.define(:frequency, :amounts, :varying) do
    # After a price increase only the new price is right. A bill that always varies has none, so
    # any amount that was paid will do.
    def prices = varying ? amounts : [ amounts.last ]
  end

  History = Data.define(:case_name, :number, :provider, :merchant, :income, :payments, :expected)

  INTERVALS = {
    "weekly" => 7.days, "biweekly" => 14.days, "four_weekly" => 28.days, "semimonthly" => 15.days,
    "monthly" => 1.month, "quarterly" => 3.months, "semiannual" => 6.months, "annual" => 12.months
  }.freeze

  # `set` picks another batch of histories from the same recipes.
  def initialize(recipes, set:)
    @as_of = recipes.fetch("as_of")
    @cases = recipes.fetch("cases")
    @histories_per_case = recipes.fetch("histories_per_case")
    @set = set
  end

  def histories
    @cases.flat_map do |name, recipe|
      Array.new(@histories_per_case) { |number| history(name, recipe, number) }
    end
  end

  private
    def history(name, recipe, number)
      @random = Random.new(Zlib.crc32("#{@set}/#{name}/#{number}"))
      provider = pick(recipe.fetch("providers"))
      bank_text = pick(recipe["bank_texts"])

      series = build_series(recipe.fetch("series", []))
      purchases = recipe.fetch("purchases", []).flat_map { |purchase| visits(purchase) }
      paid = (series.flat_map { |one| one[:paid] } + purchases).sort_by(&:first)

      History.new(
        case_name: name,
        number: number,
        provider: provider,
        merchant: bank_text.nil?,
        income: recipe.fetch("income", false),
        payments: paid.map { |date, amount| Payment.new(date:, amount:, name: entry_name(bank_text, provider, date)) },
        expected: series.reject { |one| one[:cancelled] }
                        .map { |one| Series.new(frequency: one[:every], amounts: one[:paid].map(&:last), varying: one[:varying]) }
      )
    end

    def build_series(recipes)
      first_due = first_price = nil

      recipes.map do |recipe|
        every = recipe.fetch("every")
        due = recipe["days_after_first"] ? last_due_after(first_due, recipe) : last_due(recipe)
        price = recipe["amount"] == "same" ? first_price : pick(recipe.fetch("amount"))
        first_due ||= due
        first_price ||= price

        dates = booked_dates(recipe, due)
        {
          every: every,
          paid: dates.zip(prices(recipe, price, dates)),
          varying: recipe.key?("varies_percent") || recipe.key?("winter_percent"),
          cancelled: recipe.key?("cancelled_days_ago")
        }
      end
    end

    def last_due(recipe)
      return @as_of - pick(recipe["cancelled_days_ago"]) if recipe["cancelled_days_ago"]

      days = (@as_of - (@as_of - INTERVALS.fetch(recipe.fetch("every")))).to_i
      @as_of - @random.rand(0...days)
    end

    # A second contract has already been billed this month, unless that day is still to come.
    def last_due_after(first_due, recipe)
      due = first_due + pick(recipe["days_after_first"])
      due > @as_of ? due - 1.month : due
    end

    # The booking days, oldest first. Two extra due dates cover the ones that would only be booked
    # after today.
    def booked_dates(recipe, due)
      count = pick(recipe.fetch("payments")) + recipe.fetch("skipped", 0)
      booked = due_dates(recipe, due, count + 2).map { |date| move_off_weekend(date, recipe["booking"]) + (pick(recipe["delay"]) || 0) }
      booked = booked.select { |date| date <= @as_of }.last(count)

      recipe.fetch("skipped", 0).times { booked.delete_at(@random.rand(1...booked.size - 1)) }
      if recipe["late_once"]
        late = @random.rand(1...booked.size - 1)
        booked[late] += pick(recipe["late_once"])
      end
      booked
    end

    # Counted back from the last due date, so a bill on the 31st returns to the 31st after a
    # shorter month.
    def due_dates(recipe, due, count)
      every = recipe.fetch("every")
      return semimonthly_dates(due, count) if every == "semimonthly"

      dates = Array.new(count) { |index| due - (INTERVALS.fetch(every) * index) }
      dates.map!(&:end_of_month) if recipe["month_end"]
      dates.reverse
    end

    # Paid on the 15th and on the last day of the month.
    def semimonthly_dates(due, count)
      months = Array.new(count) { |index| due.beginning_of_month - index.months }
      months.flat_map { |month| [ month + 14, month.end_of_month ] }.sort.last(count)
    end

    def move_off_weekend(date, booking)
      return date if booking.nil? || date.on_weekday?

      booking == "next_business_day" ? date.next_occurring(:monday) : date.prev_occurring(:friday)
    end

    def prices(recipe, price, dates)
      count = dates.size
      factors = if (percent = recipe["varies_percent"])
        Array.new(count) { 1 + @random.rand(-percent.to_f..percent.to_f) / 100 }
      elsif (percent = recipe["winter_percent"])
        dates.map { |date| 1 + Math.cos((date.yday - 15) / 365.0 * 2 * Math::PI) * percent / 100.0 }
      elsif (percent = pick(recipe["yearly_increase_percent"]))
        Array.new(count) { |index| (1 + percent / 100.0)**index }
      elsif (percent = pick(recipe["increase_percent"]))
        increased_at = @random.rand(1...count)
        Array.new(count) { |index| index < increased_at ? 1 : 1 + percent / 100.0 }
      else
        Array.new(count, 1)
      end

      factors.map { |factor| (price * factor).round(2) }
    end

    def visits(recipe)
      return monthly_visits(recipe) if recipe["monthly_give_or_take"]

      date = @as_of - pick(recipe.fetch("for_days"))
      price = pick(recipe["amount"]) if recipe["same_price"]

      visits = []
      loop do
        date += pick(recipe.fetch("every_days"))
        date += (recipe["weekday"] - date.wday) % 7 if recipe["weekday"]
        break if date > @as_of

        visits << [ date, price || pick(recipe.fetch("amount")) ]
      end
      visits
    end

    def monthly_visits(recipe)
      first = @as_of - pick(recipe.fetch("for_days"))
      days_off = recipe["monthly_give_or_take"]

      visits = []
      while (date = first + visits.size.months + @random.rand(-days_off..days_off)) <= @as_of
        visits << [ date, pick(recipe.fetch("amount")) ]
      end
      visits
    end

    def entry_name(bank_text, provider, date)
      return provider if bank_text.nil?

      format(bank_text, provider: provider.upcase, date: date.strftime("%d.%m.%y"), reference: @random.rand(10**9..10**10 - 1))
    end

    def pick(value)
      case value
      when Array then value.sample(random: @random)
      when Hash
        number = @random.rand(value.fetch("from")..value.fetch("to"))
        number.is_a?(Float) ? number.round(2) : number
      else value
      end
    end
end
