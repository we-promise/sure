require "test_helper"

class Transactions::UnpricedWalletUnitsViewTest < ActionView::TestCase
  test "an unpriced wallet transfer shows the coins it moved and no currency value" do
    entry = wallet_entry(extra: { "onchain_wallet" => { "amount" => "0.00102413", "symbol" => "BTC" } })

    html = render(partial: "transactions/transaction", locals: { entry: entry, balance_trend: nil, view_ctx: "account" })

    assert_includes html, "+0.00102413 BTC"
    assert_not_includes html, "$0.00"
  end

  test "an ordinary transaction keeps its money amount" do
    entry = wallet_entry(extra: {})

    html = render(partial: "transactions/transaction", locals: { entry: entry, balance_trend: nil, view_ctx: "account" })

    assert_includes html, "$0.00"
  end

  test "unpriced_wallet_units reads the raw movement and ignores anything malformed" do
    assert_equal [ BigDecimal("-0.5"), "ETH" ], units_for({ "amount" => "-0.5", "symbol" => "ETH" })
    assert_nil units_for({ "amount" => "abc" })
    assert_nil units_for({ "amount" => "0" })
    assert_nil Transaction.new(extra: {}, entry: Entry.new(amount: 0)).unpriced_wallet_units
  end

  test "unpriced_wallet_units gives way to an amount typed in later" do
    assert_nil units_for({ "amount" => "1", "symbol" => "BTC" }, amount: 42)
  end

  private
    def units_for(movement, amount: 0)
      Transaction.new(extra: { "onchain_wallet" => movement }, entry: Entry.new(amount: amount)).unpriced_wallet_units
    end

    def wallet_entry(extra:)
      accounts(:crypto).entries.create!(
        name: "Received BTC",
        date: Date.current,
        amount: 0,
        currency: "USD",
        excluded: true,
        source: "onchain_wallet",
        entryable: Transaction.new(extra: extra)
      )
    end
end
