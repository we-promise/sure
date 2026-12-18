# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261217120000_add_manual_to_security_prices")

class AddManualToSecurityPricesMigrationTest < ActiveSupport::TestCase
  test "marks only the closes of a security that shows no sign of a provider" do
    untracked = Security.create!(ticker: "MYFUND", name: "My Fund", offline: true)
    entered = [ price(untracked, 3), price(untracked, 2) ]

    formerly_priced = Security.create!(ticker: "WASPRICED", name: "Was Priced", offline: true)
    formerly_priced_rows = [ price(formerly_priced, 3), price(formerly_priced, 2, carried_forward: true) ]

    with_history_start = Security.create!(ticker: "LISTED", name: "Listed", offline: true, first_provider_price_on: 1.year.ago.to_date)

    others = [
      Security.create!(ticker: "ONLINE", name: "Online"),
      Security.create!(ticker: "ASSIGNED", name: "Assigned", offline: true, price_provider: "yahoo_finance"),
      Security.create!(ticker: "DOWN", name: "Down", offline: true, offline_reason: "health_check_failed"),
      with_history_start
    ].map { |security| price(security, 3) }

    ActiveRecord::Migration.suppress_messages { AddManualToSecurityPrices.new.up }

    assert_equal [ true, true ], entered.map { |row| row.reload.manual }
    assert_equal [ false ] * 6, [ *formerly_priced_rows, *others ].map { |row| row.reload.manual }
  end

  private
    def price(security, days_ago, **attributes)
      security.prices.create!(date: days_ago.days.ago.to_date, price: 100, currency: "USD", **attributes)
    end
end
