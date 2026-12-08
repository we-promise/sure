# frozen_string_literal: true

require "test_helper"

class MercuryItemsHelperTest < ActionView::TestCase
  test "mercury_account_options disambiguates colliding unnamed credit cards" do
    accounts = [
      { id: "card_1234", name: "Mercury Credit", status: "active", type: "credit" },
      { id: "card_5678", name: "Mercury Credit", last4: "9012", status: "active", type: "credit" }
    ]

    options = mercury_account_options(accounts)

    assert_equal [ "card_1234", "card_5678" ], options.map(&:id)
    assert_equal [ "Mercury Credit •••• 1234", "Mercury Credit •••• 9012" ], options.map(&:name)
  end

  test "mercury_account_options preserves single unnamed card label" do
    accounts = [
      { id: "card_1234", name: "Mercury Credit", status: "active", type: "credit" }
    ]

    options = mercury_account_options(accounts)

    assert_equal [ "Mercury Credit" ], options.map(&:name)
  end
end
