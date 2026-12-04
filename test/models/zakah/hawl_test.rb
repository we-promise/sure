require "test_helper"

class Zakah::HawlTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @hawl = Zakah::Hawl.new(@user)
  end

  test "without a setting nothing is known and nothing is saved" do
    status = assert_no_difference("ZakahSetting.count") { @hawl.status(Date.current) }

    assert_unknown status
  end

  test "a start date nobody confirmed is not used" do
    ZakahSetting.create!(user: @user, hawl_start_on: Date.new(2025, 6, 26))

    assert_unknown @hawl.status(Date.current)
  end

  test "the confirmed start date gives its Hijri anniversary" do
    confirm Date.new(2025, 6, 26)

    status = @hawl.status(Date.new(2026, 1, 1))

    assert_nil status.found_start_on
    assert_equal Date.new(2025, 6, 26), status.confirmed_start_on
    assert_equal hijri(1447, 1, 1), status.confirmed_start_hijri
    assert_equal Date.new(2026, 6, 16), status.anniversary_on
    assert_equal hijri(1448, 1, 1), status.anniversary_hijri
    assert_empty status.gaps
  end

  test "a start date found but not confirmed is ignored; a confirmed one shows" do
    setting = ZakahSetting.create!(user: @user, hawl_start_on: Date.new(2025, 6, 26))
    assert_nil @hawl.status(Date.current).confirmed_start_on

    setting.confirm_hawl_start(Date.new(2025, 6, 26))

    assert_equal Date.new(2025, 6, 26), Zakah::Hawl.new(@user.reload).status(Date.current).confirmed_start_on
  end

  test "complete from the anniversary on" do
    confirm Date.new(2025, 6, 26)

    assert_not @hawl.status(Date.new(2026, 6, 15)).complete
    assert @hawl.status(Date.new(2026, 6, 16)).complete
    assert @hawl.status(Date.new(2026, 6, 17)).complete
  end

  test "day 30 counts to the last day of a 29-day month" do
    confirm Date.new(2024, 4, 9) # 30 Ramadan 1445; Ramadan 1446 has 29 days

    status = @hawl.status(Date.new(2025, 1, 1))

    assert_equal Date.new(2025, 3, 29), status.anniversary_on
    assert_equal hijri(1446, 9, 29), status.anniversary_hijri
  end

  test "a start date outside the calendar is a gap, not an error" do
    confirm Date.new(1900, 1, 1)

    status = @hawl.status(Date.current)

    assert_equal Date.new(1900, 1, 1), status.confirmed_start_on
    assert_nil status.confirmed_start_hijri
    assert_nil status.anniversary_on
    assert_not status.complete
    assert_includes status.gaps, outside_gap(Date.new(1900, 1, 1))
  end

  test "an anniversary past the end of the calendar is a gap" do
    travel_to Date.new(2077, 6, 1)
    confirm Date.new(2077, 1, 1)

    status = @hawl.status(Date.current)

    assert_equal hijri(1500, 2, 6), status.confirmed_start_hijri
    assert_nil status.anniversary_on
    assert_includes status.gaps, Zakah::Gap.new(reason: :outside_calendar_range, subject: :anniversary_on)
  end

  test "history_check keeps the lines' history gaps and the accounts whose history starts later" do
    start_on = Date.new(2025, 6, 26)
    later = accounts(:depository)
    earlier = accounts(:credit_card)
    no_history = accounts(:other_asset)
    lines = [
      line(later, history_starts_on: start_on + 30, gaps: [ Zakah::Gap.new(reason: :before_history, subject: later) ]),
      line(accounts(:investment), history_starts_on: start_on + 2,
                                  gaps: [ Zakah::Gap.new(reason: :before_history, subject: accounts(:investment)) ]),
      line(earlier, history_starts_on: start_on - 30, gaps: [ Zakah::Gap.new(reason: :missing_fx_rate, subject: earlier) ]),
      line(no_history, history_starts_on: nil, gaps: [ Zakah::Gap.new(reason: :missing_asset_kind, subject: no_history),
                                                      Zakah::Gap.new(reason: :no_balance_history, subject: no_history) ])
    ]
    breakdown = Zakah::NetWealth::Breakdown.new(lines: lines, zakatable_total: nil, eligible_debt: nil,
                                                surplus_assets: nil, earned_interest: nil, interest_owed: nil,
                                                gaps: [ Zakah::Gap::NOT_BUILT, Zakah::Gap.new(reason: :missing_amount) ])

    check = Zakah::Hawl.history_check(breakdown, on: start_on)

    assert_equal %i[before_history before_history missing_fx_rate missing_asset_kind no_balance_history], check.gaps.map(&:reason)
    assert_equal [ [ later, start_on + 30 ], [ accounts(:investment), start_on + 2 ] ], check.accounts
  end

  test "history_check of a breakdown without history gaps is empty" do
    breakdown = Zakah::NetWealth::Breakdown.new(lines: [], zakatable_total: nil, eligible_debt: nil, surplus_assets: nil,
                                                earned_interest: nil, interest_owed: nil, gaps: [ Zakah::Gap::NOT_BUILT ])

    check = Zakah::Hawl.history_check(breakdown, on: Date.new(2025, 6, 26))

    assert_empty check.gaps
    assert_empty check.accounts
  end

  private
    def line(account, history_starts_on:, gaps:)
      Zakah::NetWealth::Line.new(account: account, value: nil, ruling_key: nil, treatment: nil, debt_offset: nil, gaps: gaps,
                                 history_starts_on: history_starts_on)
    end

    def confirm(date)
      ZakahSetting.create!(user: @user, hawl_start_on: date, hawl_confirmed_at: Time.current)
    end

    def hijri(year, month, day) = Zakah::HijriDate.new(year: year, month: month, day: day)

    def outside_gap(date) = Zakah::Gap.new(reason: :outside_calendar_range, subject: :hawl_start_on, on: date)

    def assert_unknown(status)
      assert_not status.complete
      assert_nil status.found_start_on
      assert_nil status.confirmed_start_on
      assert_nil status.confirmed_start_hijri
      assert_nil status.anniversary_on
      assert_nil status.anniversary_hijri
      assert_equal [ Zakah::Gap::NOT_BUILT ], status.gaps
    end
end
