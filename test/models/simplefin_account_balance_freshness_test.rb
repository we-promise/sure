require "test_helper"

class SimplefinAccountBalanceFreshnessTest < ActiveSupport::TestCase
  setup do
    @now = Time.zone.parse("2026-12-24 12:00:00")
  end

  test "recent provider balance is fresh" do
    account = SimplefinAccount.new(balance_date: @now - 12.hours)
    assert_equal :fresh, account.balance_freshness(now: @now)
  end

  test "provider balance older than 96 hours is stale" do
    account = SimplefinAccount.new(balance_date: @now - 97.hours)
    assert_equal :stale, account.balance_freshness(now: @now)
  end

  test "exactly 96 hours old is fresh" do
    account = SimplefinAccount.new(balance_date: @now - 96.hours)
    assert_equal :fresh, account.balance_freshness(now: @now)
  end

  test "weekend-old provider balance is still recent" do
    account = SimplefinAccount.new(balance_date: @now - 72.hours)
    assert_equal :fresh, account.balance_freshness(now: @now)
  end

  test "summarizes freshness using a common reference time" do
    accounts = [
      SimplefinAccount.new(balance_date: @now - 72.hours),
      SimplefinAccount.new(balance_date: @now - 120.hours),
      SimplefinAccount.new(balance_date: nil)
    ]

    summary = SimplefinAccount.balance_freshness_summary(accounts, now: @now)

    assert_equal({ fresh: 1, stale: 1, unknown: 1 }, summary[:counts])
    assert_equal [ :fresh, :stale, :unknown ], summary[:rows].map(&:last)
  end

  test "missing provider timestamp is unknown" do
    account = SimplefinAccount.new(balance_date: nil)
    assert_equal :unknown, account.balance_freshness(now: @now)
  end

  test "future provider timestamp is unknown" do
    account = SimplefinAccount.new(balance_date: @now + 1.hour)
    assert_equal :unknown, account.balance_freshness(now: @now)
  end

  test "recent fetch does not make an old balance fresh" do
    account = SimplefinAccount.new(
      balance_date: @now - 120.hours,
      account_requested_at: @now
    )
    assert_equal :stale, account.balance_freshness(now: @now)
  end
end
