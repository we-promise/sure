require "test_helper"

class BalanceSheet::NetWorthVelocityTest < ActiveSupport::TestCase
  include BalanceTestHelper
  include SqlQueryCapture

  DAYS_PER_MONTH = BigDecimal("365.2425") / 12

  setup do
    @family = families(:empty)
    @today = Date.current
    # 30 days ending today, and the 30 days before it.
    @period = Period.custom(start_date: @today - 29, end_date: @today)
    @prior = Period.custom(start_date: @today - 59, end_date: @today - 30)
    @account = @family.accounts.create!(name: "Savings", currency: "USD", balance: 0, accountable: Depository.new)
  end

  test "a flat series has zero velocity" do
    track(history_from: @prior.start_date) { 10_000 }

    assert_equal 0, velocity.velocity.amount
  end

  test "velocity is the change over the period, per month" do
    track(history_from: @prior.start_date) { |date| date <= @period.start_date ? 10_000 : 10_000 + (date - @period.start_date).to_i * 100 }

    # 29 days from the first point to the last, 100 a day.
    assert_in_delta 2_900 / 29.0 * DAYS_PER_MONTH, velocity.velocity.amount, 0.01
  end

  test "a falling series has negative velocity" do
    track(history_from: @prior.start_date) { |date| 20_000 - [ (date - @period.start_date).to_i, 0 ].max * 50 }

    assert_operator velocity.velocity.amount, :<, 0
  end

  test "momentum is positive when growth speeds up" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }

    assert_operator velocity.momentum.amount, :>, 0
  end

  test "momentum flips sign when growth slows" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 3_000, current_gain: 1_000) }

    assert_operator velocity.velocity.amount, :>, 0, "net worth is still growing"
    assert_operator velocity.momentum.amount, :<, 0, "but more slowly than before"
  end

  test "momentum is zero when the pace holds" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 2_000, current_gain: 2_000) }

    assert_in_delta 0, velocity.momentum.amount, 0.5
  end

  test "momentum is the difference between this period's velocity and the prior period's" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }

    expected = (BigDecimal(2_000) / 29) * DAYS_PER_MONTH
    assert_in_delta expected, velocity.momentum.amount, 0.5
  end

  test "the prior period is the same length, ending the day before this one starts" do
    prior = velocity.prior_period

    assert_equal @prior.start_date, prior.start_date
    assert_equal @prior.end_date, prior.end_date
    assert_equal @period.days, prior.days
  end

  test "there is no velocity when the family has no history" do
    assert_nil velocity.velocity
    assert_nil velocity.momentum
  end

  # Before the first entry the net worth series reads zero, so a prior window that
  # starts earlier than the data would look like a flat period and momentum would
  # simply equal velocity. It is withheld instead.
  test "momentum is withheld when history starts inside the prior period" do
    track(history_from: @prior.start_date + 5) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }

    assert_not_nil velocity.velocity
    assert_nil velocity.momentum
  end

  test "momentum is available when history starts exactly where the prior period does" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }

    assert_not_nil velocity.momentum
  end

  # An account added mid-period moves net worth from nothing to its balance. That
  # is not growth, so neither figure is offered until a full period is covered.
  test "velocity is withheld when history starts inside the period" do
    track(history_from: @period.start_date + 3) { |date| level(date, prior_gain: 0, current_gain: 3_000) }

    assert_nil velocity.velocity
    assert_nil velocity.momentum
  end

  # One account with a long history must not vouch for another that opens inside
  # the window: its balance arrives from nothing, and the series counts that as
  # growth.
  test "velocity is withheld when any account's history starts inside the period" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    newcomer = @family.accounts.create!(name: "New", currency: "USD", balance: 0, accountable: Depository.new)
    newcomer.entries.create!(
      name: "Opening", date: @period.start_date + 3, amount: 5_000, currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )
    ((@period.start_date + 3)..@today).each { |date| create_balance(account: newcomer, date: date, balance: 5_000) }

    assert_nil velocity.velocity
    assert_nil velocity.momentum
  end

  test "an account with no entries does not hold the figures back" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    @family.accounts.create!(name: "Empty", currency: "USD", balance: 0, accountable: Depository.new)

    assert_not_nil velocity.velocity
    assert_not_nil velocity.momentum
  end

  # The series reads Balance rows, not entries, so an account whose history is
  # only balances (a provider that sends balances without transactions) arrives
  # from nothing just the same and must hold the figures back.
  test "velocity is withheld when an account with only balances starts inside the period" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    newcomer = @family.accounts.create!(name: "Balances only", currency: "USD", balance: 0, accountable: Depository.new)
    ((@period.start_date + 3)..@today).each { |date| create_balance(account: newcomer, date: date, balance: 5_000) }

    assert_empty newcomer.entries, "precondition: no entries, only balances"
    assert_nil velocity.velocity
    assert_nil velocity.momentum
  end

  # An account that opens after a window ends reads zero throughout it, so it
  # cannot distort that window and must not withhold it.
  test "an account opened after the prior period does not withhold momentum" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    newcomer = @family.accounts.create!(name: "New", currency: "USD", balance: 0, accountable: Depository.new)
    newcomer.entries.create!(
      name: "Opening", date: @period.start_date, amount: 5_000, currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )
    (@period.start_date..@today).each { |date| create_balance(account: newcomer, date: date, balance: 5_000) }

    assert_not_nil velocity.velocity
    assert_not_nil velocity.momentum
  end

  test "an account opened after a past period does not withhold its figures" do
    earlier = @today - 200
    track(history_from: earlier - 120, from: earlier - 120, to: @today) { 1_000 }
    newcomer = @family.accounts.create!(name: "New", currency: "USD", balance: 0, accountable: Depository.new)
    newcomer.entries.create!(
      name: "Opening", date: @today - 10, amount: 5_000, currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )
    period = Period.custom(start_date: earlier - 29, end_date: earlier)

    result = BalanceSheet::NetWorthVelocity.new(BalanceSheet.new(@family), period: period)

    assert_not_nil result.velocity
    assert_not_nil result.momentum
  end

  # The series is not drawn from a pending transaction, so one dated before the
  # real history must not stand in for it.
  test "a pending transaction dated before the history does not count as history" do
    track(history_from: @period.start_date + 3) { |date| level(date, prior_gain: 0, current_gain: 3_000) }
    @account.entries.create!(
      name: "Pending", date: @prior.start_date - 5, amount: 10, currency: "USD",
      entryable: Transaction.new(extra: { "simplefin" => { "pending" => true } })
    )

    assert_nil velocity.velocity
  end

  # ------------------------------------------------------- closed accounts

  # Net worth drops an account from the day it was disabled. That is not money
  # lost, and leaving the lower level behind is not a pickup in pace.
  test "an account closed inside the period withholds both figures" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    before = velocity
    assert_not_nil before.velocity
    assert_not_nil before.momentum

    close_account_worth 50_000, on: @period.start_date + 10

    assert_nil velocity.velocity
    assert_nil velocity.momentum
  end

  test "an account closed inside the prior period withholds only momentum" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    expected = velocity.velocity

    close_account_worth 50_000, on: @prior.start_date + 10

    assert_equal expected, velocity.velocity
    assert_nil velocity.momentum
  end

  # It counts up to the day before it was disabled, so these are the closings on
  # either side of each end of the period.
  test "a closing withholds velocity only when the account drops out after the first point and by the last" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    account = close_account_worth(50_000, on: @period.start_date)

    { @period.start_date => true, @period.start_date + 1 => false, @period.end_date => false, @period.end_date + 1 => true }.each do |closed_on, shown|
      account.update_columns(disabled_at: closed_on.in_time_zone.noon)
      Rails.cache.clear

      assert_equal shown, velocity.velocity.present?, "closed on day #{(closed_on - @period.start_date).to_i} of the period"
    end
  end

  test "an account emptied before it was closed does not withhold the figures" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    expected = [ velocity.velocity, velocity.momentum ]

    # 50,000 until the day the prior period starts, nothing since.
    emptied = close_account_worth(0, on: @period.start_date + 10)
    create_balance(account: emptied, date: @prior.start_date - 1, balance: 50_000)
    Rails.cache.clear

    assert_equal expected, [ velocity.velocity, velocity.momentum ]
  end

  # The other account has the money from the same day, so net worth never moved.
  test "an account emptied on the day it was closed does not withhold the figures" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    closed_on = @period.start_date + 10
    closed = close_account_worth(50_000, on: closed_on)
    assert_nil velocity.velocity, "precondition: closed with its balance"

    closed.balances.where(date: closed_on..).delete_all
    emptied = create_balance(account: closed, date: closed_on + 1, balance: 0)
    Rails.cache.clear
    assert_nil velocity.velocity, "emptied the day after"

    emptied.update!(date: closed_on)
    Rails.cache.clear

    assert_not_nil velocity.velocity
    assert_not_nil velocity.momentum
  end

  # The series reads the account's own currency only.
  test "a closed account's balance in a currency it no longer uses does not count" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    @family.accounts.create!(name: "Euro account", currency: "EUR", balance: 0, accountable: Depository.new)
    closed = close_account_worth(0, on: @period.start_date + 10)
    create_balance(account: closed, date: @prior.start_date - 1, balance: 50_000)
    stale = create_balance(account: closed, date: @period.start_date + 10, balance: 50_000, currency: "EUR")
    closed.balances.where(date: stale.date, currency: "USD").delete_all
    Rails.cache.clear

    assert_not_nil velocity.velocity
  end

  # Balances keep four decimals; what rounds to nothing on screen is nothing.
  test "a closed account's residue counts only from the currency's smallest unit shown" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    set_rate_for_yen
    closed = close_account_worth(0, on: @period.start_date + 10)

    { [ "USD", 0.0049 ] => true, [ "USD", 0.005 ] => false, [ "JPY", 0.49 ] => true, [ "JPY", 0.5 ] => false }.each do |(currency, residue), shown|
      closed.update_columns(currency: currency)
      closed.balances.update_all(currency: currency, start_cash_balance: residue)
      Rails.cache.clear

      assert_equal shown, velocity.velocity.present?, "#{residue} #{currency}"
    end
  end

  # It was closed before it held anything, so the series never had it.
  test "an account whose first balance is after it closed does not withhold the figures" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    first = @period.start_date + 10
    closed = account_worth { |date| date < first ? 0 : 50_000 }
    closed.update_columns(status: "disabled", disabled_at: (@prior.start_date - 5).in_time_zone.noon)

    assert_not_nil velocity.velocity
    assert_not_nil velocity.momentum

    # Counted for its last day only, which is its first.
    closed.update_columns(disabled_at: (@today + 1).in_time_zone.noon)
    closed.balances.where(date: ...@today).delete_all
    Rails.cache.clear
    assert_nil velocity.velocity
  end

  # ------------------------------------------------ periods that end ahead

  # The family's month ends in the future, and net worth is flat from today on.
  test "a period still running is measured to the family's today" do
    travel_to Time.utc(2026, 7, 1, 23, 30) do
      Time.use_zone("Asia/Tokyo") do
        @today = Date.current
        assert_equal Date.new(2026, 7, 2), @today, "a day ahead of UTC"
        @family.update!(month_start_day: 5)
        period = Period.current_month_for(@family)
        assert_equal Date.new(2026, 7, 4), period.end_date
        # 100 a day in the 28 days so far, 40 a day in the 28 before.
        prior_start = Date.new(2026, 5, 8)
        track(history_from: prior_start) do |date|
          10_000 + 40 * [ (date - prior_start).to_i, 27 ].min + 100 * [ (date - period.start_date).to_i, 0 ].max
        end

        result = pace(period)

        assert_in_delta 100 * DAYS_PER_MONTH, result.velocity.amount, 0.01
        assert_in_delta 60 * DAYS_PER_MONTH, result.momentum.amount, 0.01
        assert_equal prior_start..Date.new(2026, 6, 4), result.prior_period.date_range
      end
    end
  end

  test "a period that has not started has no figures" do
    track(history_from: @prior.start_date) { 10_000 }

    [ 0, 1 ].each do |ahead|
      period = Period.custom(start_date: @today + ahead, end_date: @today + 30)
      result = BalanceSheet::NetWorthVelocity.new(BalanceSheet.new(@family), period: period)

      assert_nil result.velocity
      assert_nil result.momentum
    end
  end

  # -------------------------------------------------------- short periods

  # Over a few days, one payday would read as many times itself a month.
  test "both figures need 28 days, the shortest month" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }

    { 27 => false, 28 => true }.each do |days, shown|
      result = pace(Period.custom(start_date: @today - (days - 1), end_date: @today))

      assert_equal [ shown, shown ], [ result.velocity.present?, result.momentum.present? ], "#{days} days"
    end
  end

  test "a period still running needs 28 days so far, however long it is" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }

    { 27 => false, 28 => true }.each do |days, shown|
      result = pace(Period.custom(start_date: @today - (days - 1), end_date: @today + 300))

      assert_equal [ shown, shown ], [ result.velocity.present?, result.momentum.present? ], "#{days} days so far"
    end
  end

  test "of the picker's presets, only those that reach 28 days have figures" do
    { Date.new(2026, 3, 10) => %w[last_30_days last_90_days last_month current_year],
      Date.new(2026, 3, 27) => %w[last_30_days last_90_days last_month current_year],
      Date.new(2026, 3, 28) => %w[last_30_days last_90_days last_month current_month current_year] }.each do |today, shown|
      travel_to today.in_time_zone.noon do
        @today = today
        track(history_from: Date.new(2025, 7, 1)) { |date| 10_000 + (date - Date.new(2025, 7, 1)).to_i * 10 }
        assert_equal 28, Period.last_month_for(@family).days, "February"

        presets = %w[last_day current_week last_7_days last_30_days last_90_days last_month current_month current_year]
        results = presets.index_with { |key| pace(Period.from_key(key)) }

        assert_equal shown.sort, results.select { |_key, result| result.velocity }.keys.sort, "velocity on #{today}"
        assert_equal shown.sort, results.select { |_key, result| result.momentum }.keys.sort, "momentum on #{today}"
        @account.entries.destroy_all
        @account.balances.delete_all
      end
    end
  end

  # ------------------------------------------------- where history starts

  # Zeros a sync lays down are not history, before a broker's first snapshot or
  # after the opening balance an account gets two years back by default.
  test "an account that read zero until money arrived inside the period withholds the figures" do
    { "linked broker" => ->(account) { link(account) },
      "unlinked broker" => ->(account) { },
      "new savings account" => ->(account) { opening_anchor(account, date: @today - 730, amount: 0) } }.each do |kind, set_up|
      track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) } if @account.balances.none?
      account = account_worth(accountable: kind.include?("broker") ? Investment.new : Depository.new) { |date| date < @period.start_date + 10 ? 0 : 50_000 }
      set_up.call(account)
      activity(account, date: @period.start_date + 10)
      Rails.cache.clear

      assert_nil velocity.velocity, kind
      assert_nil velocity.momentum, kind

      account.destroy!
      Rails.cache.clear
      assert_not_nil velocity.momentum, "without the #{kind}"
    end
  end

  # What the money left is the same day's fall in the other account, but the
  # model cannot tell it from money arriving, so it withholds rather than guesses.
  test "a savings account opened inside the period from another account withholds the figures" do
    track(history_from: @prior.start_date) { |date| date < @period.start_date + 10 ? 10_000 : 6_000 }
    account_worth { |date| date < @period.start_date + 10 ? 0 : 4_000 }

    assert_nil velocity.velocity
  end

  test "an account with a balance throughout does not withhold the figures, wherever its activity starts" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    account = account_worth(accountable: Investment.new) { 50_000 }
    activity(account, date: @period.start_date + 10)
    assert_not_nil velocity.momentum, "entered by hand"

    link(account)
    assert_not_nil velocity.momentum, "then linked"

    provider = account.account_providers.first
    [ [ @prior.start_date, "OLD" ], [ @period.start_date + 12, "NEW" ] ].each do |date, ticker|
      account.holdings.create!(security: Security.create!(ticker: ticker, name: ticker), date: date, qty: 1, price: 50_000,
                               amount: 50_000, currency: "USD", account_provider: provider)
    end
    assert_not_nil velocity.momentum, "after its holdings changed"
  end

  # A linked account's current balance is an entry dated today.
  test "an account that has always been empty does not withhold the figures" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    account = account_worth { 0 }
    opening_anchor(account, date: @today - 20, amount: 0)
    account.entries.create!(name: "Current", date: @today, amount: 0, currency: "USD", entryable: Valuation.new(kind: "current_anchor"))

    assert_not_nil velocity.velocity
    assert_not_nil velocity.momentum
  end

  # An entry says something happened, not that there was money: with zeros since,
  # the balance that arrives is still the first.
  test "an old entry does not start the history of an account that read zero until now" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    broker = account_worth(accountable: Investment.new) { |date| date < @period.start_date + 10 ? 0 : 50_000 }
    link(broker)
    activity(broker, date: @prior.start_date - 300)
    broker.entries.create!(name: "Value", date: @prior.start_date - 200, amount: 10, currency: "USD", entryable: Valuation.new)

    assert_nil velocity.velocity
    assert_nil velocity.momentum
  end

  test "a card paid off before the prior period and used again does not withhold the figures" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    card = account_worth(accountable: CreditCard.new) { |date| date < @period.start_date + 10 ? 0 : 300 }
    create_balance(account: card, date: @prior.start_date - 30, balance: 800)

    assert_not_nil velocity.velocity
    assert_not_nil velocity.momentum
  end

  test "a residue starts the history only from the currency's smallest unit shown" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    set_rate_for_yen
    account = account_worth { 0 }

    { [ "USD", 0.0049 ] => true, [ "USD", 0.005 ] => false, [ "JPY", 0.49 ] => true, [ "JPY", 0.5 ] => false }.each do |(currency, residue), shown|
      account.update_columns(currency: currency)
      account.balances.update_all(currency: currency)
      account.balances.where(date: @period.start_date + 10..).update_all(start_cash_balance: residue)
      Rails.cache.clear

      assert_equal shown, velocity.velocity.present?, "#{residue} #{currency}"
    end
  end

  test "a balance in a currency the account no longer uses is not history" do
    track(history_from: @prior.start_date) { |date| level(date, prior_gain: 1_000, current_gain: 3_000) }
    @family.accounts.create!(name: "Euro account", currency: "EUR", balance: 0, accountable: Depository.new)
    account = account_worth { |date| date < @period.start_date + 10 ? 0 : 50_000 }
    account.balances.where(date: @prior.start_date).delete_all
    create_balance(account: account, date: @prior.start_date, balance: 50_000, currency: "EUR")

    assert_nil velocity.velocity
  end

  test "more accounts take no more queries" do
    track(history_from: @prior.start_date) { 10_000 }
    one = capture_sql_queries { velocity.send(:account_start_dates) }.size
    2.times { link(account_worth(accountable: Investment.new) { 50_000 }) }

    assert_equal one, capture_sql_queries { velocity.send(:account_start_dates) }.size
  end

  # The issue names NetWorthBreakdownSeriesBuilder#breakdown_series as the source,
  # which also keeps the figure on the series the Reports page draws.
  test "velocity and momentum are read from the breakdown series, one window each" do
    track(history_from: @prior.start_date) { 10_000 }
    points = ->(from, to) { [ { date: @period.start_date, value: Money.new(from, "USD") }, { date: @period.end_date, value: Money.new(to, "USD") } ] }
    current_window = { values: points.call(10_000, 12_900) }
    prior_window = { values: [ { date: @prior.start_date, value: Money.new(10_000, "USD") }, { date: @prior.end_date, value: Money.new(10_580, "USD") } ] }
    BalanceSheet::NetWorthBreakdownSeriesBuilder.any_instance.expects(:breakdown_series)
      .with(period: @period).returns(current_window)
    BalanceSheet::NetWorthBreakdownSeriesBuilder.any_instance.expects(:breakdown_series)
      .with(period: velocity.prior_period).returns(prior_window)

    result = velocity

    assert_in_delta 2_900 / 29.0 * DAYS_PER_MONTH, result.velocity.amount, 0.01
    assert_in_delta (2_900 / 29.0 - 580 / 29.0) * DAYS_PER_MONTH, result.momentum.amount, 0.01
  end

  test "a single-day period has no velocity" do
    track(history_from: @prior.start_date) { 10_000 }
    one_day = Period.custom(start_date: @today, end_date: @today)

    assert_nil BalanceSheet::NetWorthVelocity.new(BalanceSheet.new(@family), period: one_day).velocity
  end

  test "reads the period it is given, not today's date" do
    earlier = @today - 200
    track(history_from: earlier - 120, from: earlier - 120, to: @today) do |date|
      date <= earlier - 60 ? 1_000 : 1_000 + (date - (earlier - 60)).to_i * 10
    end
    period = Period.custom(start_date: earlier - 29, end_date: earlier)

    result = BalanceSheet::NetWorthVelocity.new(BalanceSheet.new(@family), period: period)

    assert_equal period.start_date - period.days, result.prior_period.start_date
    assert_not_nil result.velocity
    assert_not_nil result.momentum
  end

  private
    def velocity
      pace(@period)
    end

    def pace(period)
      BalanceSheet::NetWorthVelocity.new(BalanceSheet.new(@family), period: period)
    end

    def close_account_worth(amount, on:)
      account = account_worth { amount }
      account.update_columns(status: "disabled", disabled_at: on.in_time_zone.noon)
      account
    end

    # Another account of the family, with the balance the block gives each day.
    def account_worth(accountable: Depository.new)
      account = @family.accounts.create!(name: "Other", currency: "USD", balance: 0, accountable: accountable)
      (@prior.start_date..@today).each { |date| create_balance(account: account, date: date, balance: yield(date)) }
      account
    end

    def set_rate_for_yen
      ExchangeRate.create!(from_currency: "JPY", to_currency: "USD", date: @prior.start_date, rate: 0.01)
    end

    def link(account)
      item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      account.account_providers.create!(provider: item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
    end

    def activity(account, date:)
      account.entries.create!(name: "Deposit", date: date, amount: -50_000, currency: "USD", source: "coinstats", entryable: Transaction.new)
    end

    def opening_anchor(account, date:, amount:)
      account.entries.create!(name: "Opening", date: date, amount: amount, currency: "USD", entryable: Valuation.new(kind: "opening_anchor"))
    end

    # Net worth that gains `prior_gain` across the prior period and `current_gain`
    # across the current one, flat before and between.
    def level(date, prior_gain:, current_gain:)
      base = 10_000
      prior_progress = [ [ (date - @prior.start_date).to_i, 0 ].max, 29 ].min / 29.0
      current_progress = [ [ (date - @period.start_date).to_i, 0 ].max, 29 ].min / 29.0
      base + prior_gain * prior_progress + current_gain * current_progress
    end

    # One balance per day from `from` to `to`, and an opening-anchor entry on
    # `history_from` so the family has history exactly from then.
    def track(history_from:, from: nil, to: nil, &value)
      from ||= history_from
      to ||= @today
      @account.entries.create!(
        name: "Opening", date: history_from, amount: value.call(history_from), currency: "USD",
        entryable: Valuation.new(kind: "opening_anchor")
      )
      (from..to).each { |date| create_balance(account: @account, date: date, balance: value.call(date)) }
    end
end
