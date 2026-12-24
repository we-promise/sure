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

  private
    def windows(**)
      Security::Price::FollowedWindows.new(today: Date.current, **).to_h
    end
end
