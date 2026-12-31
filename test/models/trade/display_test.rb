require "test_helper"

class Trade::DisplayTest < ActiveSupport::TestCase
  # --- display_name -------------------------------------------------------

  test "display_name returns entry name unchanged when not a mutual fund" do
    entry = build_entry(
      name: "Buy 10 shares of AAPL",
      security: build_security(ticker: "AAPL", name: "Apple"),
      account: build_account
    )

    assert_equal "Buy 10 shares of AAPL", Trade::Display.new(entry).display_name
  end

  test "display_name replaces a trailing ticker with the security name for mutual funds" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Buy 10 shares of Vanguard Total Stock Market Index Fund",
                 Trade::Display.new(entry).display_name
  end

  test "display_name replaces the ticker anywhere in the name, not only as a suffix" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ (Mutual Fund)",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Buy 10 shares of Vanguard Total Stock Market Index Fund (Mutual Fund)",
                 Trade::Display.new(entry).display_name
  end

  test "display_name does not replace a ticker embedded in a longer word" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZSUFFIX",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Buy 10 shares of 0P0000XYZSUFFIX", Trade::Display.new(entry).display_name
  end

  test "display_name preserves the rest of the label, including quantity" do
    entry = build_entry(
      name: "Sell 2.5 shares of 0P0000XYZ",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Sell 2.5 shares of Vanguard Total Stock Market Index Fund",
                 Trade::Display.new(entry).display_name
  end

  test "display_name preserves quantity when a numeric ticker matches it" do
    entry = build_entry(
      name: "Buy 10 shares of 10",
      security: build_mutual_fund(ticker: "10", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Buy 10 shares of Vanguard Total Stock Market Index Fund",
                 Trade::Display.new(entry).display_name
  end

  test "display_name preserves generated quantity when a numeric ticker matches it" do
    entry = build_entry(
      name: Trade.build_name("buy", 10, "10"),
      security: build_mutual_fund(ticker: "10", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Buy 10.0 shares of Vanguard Total Stock Market Index Fund",
                 Trade::Display.new(entry).display_name
  end

  test "display_name preserves decimal quantity when the ticker matches it" do
    entry = build_entry(
      name: "Sell 2.5 shares of 2.5",
      security: build_mutual_fund(ticker: "2.5", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Sell 2.5 shares of Vanguard Total Stock Market Index Fund",
                 Trade::Display.new(entry).display_name
  end

  test "display_name falls back to unchanged name when name has no ticker match" do
    entry = build_entry(
      name: "Acme Capital Fund purchase",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Acme Capital Fund purchase", Trade::Display.new(entry).display_name
  end

  test "display_name escapes regex metacharacters in the ticker" do
    entry = build_entry(
      name: "Buy 10 shares of BRK.B",
      security: build_mutual_fund(ticker: "BRK.B", name: "Berkshire Hathaway Fund"),
      account: build_account
    )

    assert_equal "Buy 10 shares of Berkshire Hathaway Fund", Trade::Display.new(entry).display_name
  end

  test "display_name returns entry name unchanged when it already includes the security name" do
    entry = build_entry(
      name: "FXAIX · 10x Fidelity 500 Index Fund",
      security: build_mutual_fund(ticker: "FXAIX", name: "Fidelity 500 Index Fund"),
      account: build_account
    )

    assert_equal "FXAIX · 10x Fidelity 500 Index Fund",
                 Trade::Display.new(entry).display_name
  end

  test "display_name matches an existing security name case-insensitively" do
    entry = build_entry(
      name: "YOU BOUGHT FIDELITY 500 INDEX FUND (FXAIX) (Cash)",
      security: build_mutual_fund(ticker: "FXAIX", name: "Fidelity 500 Index Fund"),
      account: build_account
    )

    assert_equal "YOU BOUGHT FIDELITY 500 INDEX FUND (FXAIX) (Cash)",
                 Trade::Display.new(entry).display_name
  end

  test "display_name returns entry name when security name is blank" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: ""),
      account: build_account
    )

    assert_equal "Buy 10 shares of 0P0000XYZ", Trade::Display.new(entry).display_name
  end

  test "display_name returns entry name when ticker is blank" do
    entry = build_entry(
      name: "Buy 10 shares",
      security: build_mutual_fund(ticker: "", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account
    )

    assert_equal "Buy 10 shares", Trade::Display.new(entry).display_name
  end

  test "display_name returns entry name when trade has no security" do
    entry = build_entry(name: "Buy 10 shares of 0P0000XYZ", security: nil, account: build_account(subtype: "mutual_fund"))

    assert_equal "Buy 10 shares of 0P0000XYZ", Trade::Display.new(entry).display_name
  end

  # --- show_security_name? --------------------------------------------------

  test "show_security_name? is false without a security" do
    entry = build_entry(name: "Buy 10 shares", security: nil, account: build_account(subtype: "mutual_fund"))

    assert_not Trade::Display.new(entry).show_security_name?
  end

  test "show_security_name? is false when security name is blank" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: ""),
      account: build_account(subtype: "mutual_fund")
    )

    assert_not Trade::Display.new(entry).show_security_name?
  end

  test "show_security_name? is true for a mutual fund account subtype" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_security(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account(subtype: "mutual_fund")
    )

    assert Trade::Display.new(entry).show_security_name?
  end

  test "show_security_name? is false for an investment account with another subtype" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_security(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account(subtype: "brokerage")
    )

    assert_not Trade::Display.new(entry).show_security_name?
  end

  test "show_security_name? is true for a mutual fund security on a non-mutual-fund account" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account(subtype: "brokerage")
    )

    assert Trade::Display.new(entry).show_security_name?
  end

  test "show_security_name? is true for a mutual fund security on a non-investment account" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account(accountable: Depository.new)
    )

    assert Trade::Display.new(entry).show_security_name?
  end

  test "show_security_name? is false when neither account nor security indicates a mutual fund" do
    entry = build_entry(
      name: "Buy 10 shares of AAPL",
      security: build_security(ticker: "AAPL", name: "Apple"),
      account: build_account(subtype: "brokerage")
    )

    assert_not Trade::Display.new(entry).show_security_name?
  end

  test "show_security_name? is false when security asset_sub_class is another validated value" do
    entry = build_entry(
      name: "Buy 10 shares of AAPL",
      security: build_security(ticker: "AAPL", name: "Apple", asset_sub_class: "etf"),
      account: build_account(subtype: "brokerage")
    )

    assert_not Trade::Display.new(entry).show_security_name?
  end

  # --- icon_text ------------------------------------------------------------

  test "icon_text uses security ticker when available" do
    entry = build_entry(
      name: "Buy 10 shares of AAPL",
      security: build_security(ticker: "AAPL", name: "Apple"),
      account: build_account
    )

    assert_equal "AAPL", Trade::Display.new(entry).icon_text
  end

  test "icon_text falls back to entry name when ticker is blank" do
    entry = build_entry(
      name: "Buy 10 shares",
      security: build_security(ticker: "", name: "Apple"),
      account: build_account
    )

    assert_equal "Buy 10 shares", Trade::Display.new(entry).icon_text
  end

  test "icon_text falls back to entry name when no security" do
    entry = build_entry(name: "Buy 10 shares", security: nil, account: build_account)

    assert_equal "Buy 10 shares", Trade::Display.new(entry).icon_text
  end

  test "icon_text uses security name for mutual funds" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: "Vanguard Total Stock Market Index Fund"),
      account: build_account(subtype: "mutual_fund")
    )

    assert_equal "Vanguard Total Stock Market Index Fund", Trade::Display.new(entry).icon_text
  end

  test "icon_text falls back to ticker when security name is blank" do
    entry = build_entry(
      name: "Buy 10 shares of 0P0000XYZ",
      security: build_mutual_fund(ticker: "0P0000XYZ", name: ""),
      account: build_account(subtype: "mutual_fund")
    )

    assert_equal "0P0000XYZ", Trade::Display.new(entry).icon_text
  end

  # --- helpers --------------------------------------------------------------

  private
    def build_security(ticker:, name:, asset_sub_class: nil)
      Security.new(ticker: ticker, name: name, asset_sub_class: asset_sub_class)
    end

    def build_mutual_fund(ticker:, name:)
      build_security(ticker: ticker, name: name, asset_sub_class: "mutual_fund")
    end

    def build_account(subtype: nil, accountable: nil)
      accountable ||= Investment.new(subtype: subtype)
      Account.new(accountable: accountable)
    end

    def build_entry(name:, security:, account:)
      trade = Trade.new(qty: 10, price: 100, currency: "USD", security: security)
      Entry.new(name: name, account: account, entryable: trade, currency: "USD", amount: 100, date: Date.current)
    end
end
