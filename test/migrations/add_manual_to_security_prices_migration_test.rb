# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261217120000_add_manual_to_security_prices")

class AddManualToSecurityPricesMigrationTest < ActiveSupport::TestCase
  test "marks only the closes entered for a security no provider has priced" do
    untracked = Security.create!(ticker: "MYFUND", name: "My Fund", offline: true)
    entered = price(untracked, 3)
    carried = price(untracked, 2, carried_forward: true)
    provisional = price(untracked, 1, carried_forward: true, provisional: true)
    others = [
      Security.create!(ticker: "ONLINE", name: "Online"),
      Security.create!(ticker: "ASSIGNED", name: "Assigned", offline: true, price_provider: "yahoo_finance"),
      Security.create!(ticker: "DOWN", name: "Down", offline: true, offline_reason: "health_check_failed")
    ].map { |security| price(security, 3) }

    ActiveRecord::Migration.suppress_messages { AddManualToSecurityPrices.new.up }

    assert entered.reload.manual
    assert_equal [ false ] * 5, [ carried, provisional, *others ].map { |row| row.reload.manual }
  end

  private
    def price(security, days_ago, **attributes)
      security.prices.create!(date: days_ago.days.ago.to_date, price: 100, currency: "USD", **attributes)
    end
end
