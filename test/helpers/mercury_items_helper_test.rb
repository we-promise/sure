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

  test "mercury_account_options extends id tail when last 4 chars collide" do
    accounts = [
      { id: "acct_aaaa1234", name: "Mercury Credit", status: "active", type: "credit" },
      { id: "acct_bbbb1234", name: "Mercury Credit", status: "active", type: "credit" }
    ]

    options = mercury_account_options(accounts)
    names = options.map(&:name)

    assert_equal [ "acct_aaaa1234", "acct_bbbb1234" ], options.map(&:id)
    assert_equal 2, names.uniq.size
    assert_equal [ "Mercury Credit •••• a1234", "Mercury Credit •••• b1234" ], names
  end

  test "mercury_account_options falls back to id tail when last4 values collide" do
    accounts = [
      { id: "card_1111", name: "Mercury Credit", last4: "9012", status: "active", type: "credit" },
      { id: "card_2222", name: "Mercury Credit", last4: "9012", status: "active", type: "credit" }
    ]

    options = mercury_account_options(accounts)
    names = options.map(&:name)

    assert_equal 2, names.uniq.size
    assert_equal [ "Mercury Credit •••• 1111", "Mercury Credit •••• 2222" ], names
  end
end
