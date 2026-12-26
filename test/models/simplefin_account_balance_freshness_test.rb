require "test_helper"
class SimplefinAccountBalanceFreshnessTest < ActiveSupport::TestCase
  setup do
    @now = Time.zone.parse("2026-12-24 12:00:00")
  end
  test "recent provider balance is fresh" do
    account = SimplefinAccount.new(balance_date: @now - 12.hours)
    assert_equal :fresh, account.balance_freshness(now: @now)
  end
  test "provider balance older than 48 hours is stale" do
    account = SimplefinAccount.new(balance_date: @now - 49.hours)
    assert_equal :stale, account.balance_freshness(now: @now)
  end
  test "exactly 48 hours old is fresh" do
    account = SimplefinAccount.new(balance_date: @now - 48.hours)
    assert_equal :fresh, account.balance_freshness(now: @now)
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
      balance_date: @now - 60.hours,
      account_requested_at: @now
    )
    assert_equal :stale, account.balance_freshness(now: @now)
  end
end
