require "test_helper"

class Security::Price::FollowedWindowsTest < ActiveSupport::TestCase
  test "a security_id limits the windows to that security, and none when nobody follows it" do
    family = families(:empty)
    aapl, msft = securities(:aapl), securities(:msft)
    family.benchmarks.create!(security: aapl)

    assert_equal [ aapl.id ], windows(security_id: aapl.id).keys
    assert_empty windows(security_id: msft.id)

    family.watchlist_items.create!(security: msft)

    assert_equal [ msft.id ], windows(security_id: msft.id).keys
    assert_equal [ aapl.id, msft.id ].sort, windows.keys.sort
  end

  test "covers a stock plan grant's security that nobody holds, and skips a grant without one" do
    account = accounts(:investment)
    account.investment.update!(subtype: "stock_plan")
    security = Security.create!(ticker: "GRNT")
    account.equity_grants.create!(ticker: "GRNT", security: security)
    account.equity_grants.create!(ticker: "NONE")

    assert_equal [ security.id ], windows.keys
    assert_equal Date.current, windows(security_id: security.id).fetch(security.id).end_date
  end

  private
    def windows(**)
      Security::Price::FollowedWindows.new(today: Date.current, **).to_h
    end
end
