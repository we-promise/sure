require "test_helper"

class Trading212ActivitiesProcessorTest < ActiveSupport::TestCase
  fixtures :families, :trading212_items, :trading212_accounts, :accounts, :securities
  setup do
    @family = families(:dylan_family)
    @trading212_item = trading212_items(:configured_item)
    @trading212_account = trading212_accounts(:main_account)

    # Link to an investment account
    @account = @family.accounts.create!(
      name: "Test T212 Investment",
      balance: 0,
      cash_balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    @trading212_account.ensure_account_provider!(@account)
    @trading212_account.reload
  end

  # === process orders (BUY) ===

  test "processes a filled buy order as a Buy trade" do
    @trading212_account.update!(
      raw_orders_payload: [
        {
          "order" => {
            "id" => "order_001",
            "status" => "FILLED",
            "side" => "BUY",
            "instrument" => {
              "ticker" => "AAPL_US_EQ",
              "isin" => "US0378331005",
              "name" => "Apple Inc."
            },
            "filledValue" => "1750.00",
            "createdAt" => "2024-06-15T10:30:00Z"
          },
          "fill" => {
            "id" => "fill_001",
            "quantity" => "10",
            "price" => "175.00",
            "filledAt" => "2024-06-15T10:30:00Z"
          }
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:trades]
    entry = @account.entries.find_by(external_id: "trading212_order_fill_001")
    assert_not_nil entry
    assert_equal "Trade", entry.entryable_type
    assert_equal "Buy", entry.entryable.investment_activity_label
    assert entry.entryable.qty.positive?
  end

  test "processes a filled sell order as a Sell trade" do
    @trading212_account.update!(
      raw_orders_payload: [
        {
          "order" => {
            "id" => "order_002",
            "status" => "FILLED",
            "side" => "SELL",
            "instrument" => {
              "ticker" => "TSLA_US_EQ",
              "name" => "Tesla Inc."
            },
            "filledValue" => "2500.00",
            "createdAt" => "2024-06-15T10:30:00Z"
          },
          "fill" => {
            "id" => "fill_002",
            "quantity" => "10",
            "price" => "250.00",
            "filledAt" => "2024-06-15T10:30:00Z"
          }
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:trades]
    entry = @account.entries.find_by(external_id: "trading212_order_fill_002")
    assert_equal "Sell", entry.entryable.investment_activity_label
    assert entry.entryable.qty.negative?
  end

  test "stores a foreign-currency fill in the instrument currency with the wallet rate" do
    @account.update!(currency: "CZK")
    @trading212_account.update!(
      currency: "CZK",
      raw_orders_payload: [
        {
          "order" => {
            "id" => 58204391732,
            "status" => "FILLED",
            "side" => "BUY",
            "currency" => "CZK",
            "filledValue" => 3000.0,
            "instrument" => { "ticker" => "NET_US_EQ", "name" => "Cloudflare", "currency" => "USD" }
          },
          "fill" => {
            "id" => 58209573886,
            "quantity" => 0.4,
            "price" => 350.0,
            "filledAt" => "2026-10-01T13:30:03.000Z",
            "walletImpact" => { "currency" => "CZK", "netValue" => 3000.0, "fxRate" => 0.04612801 }
          }
        }
      ]
    )

    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.entries.find_by(external_id: "trading212_order_58209573886")
    assert_equal "USD", entry.currency
    assert_equal BigDecimal("140"), entry.amount
    assert_equal "USD", entry.entryable.currency
    assert_equal BigDecimal("350"), entry.entryable.price
    # 140 USD at the stored rate is the 3000 CZK the wallet was charged
    assert_in_delta 3000, entry.amount * entry.entryable.exchange_rate, 0.001
  end

  test "treats a negative fill quantity on a sell order as a sale" do
    @account.update!(currency: "CZK")
    @trading212_account.update!(
      currency: "CZK",
      raw_orders_payload: [
        {
          "order" => {
            "id" => 49502407922,
            "status" => "FILLED",
            "side" => "SELL",
            "currency" => "CZK",
            "quantity" => -2.0,
            "instrument" => { "ticker" => "IGLDd_EQ", "name" => "iShares Physical Gold", "currency" => "EUR" }
          },
          "fill" => {
            "id" => 49504676344,
            "quantity" => -2.0,
            "price" => 80.0,
            "filledAt" => "2026-04-13T10:17:54.000Z",
            "walletImpact" => { "currency" => "CZK", "netValue" => 3900.0, "fxRate" => 0.041 }
          }
        }
      ]
    )

    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.entries.find_by(external_id: "trading212_order_49504676344")
    assert_equal "Sell", entry.entryable.investment_activity_label
    assert_equal BigDecimal("-2"), entry.entryable.qty
    assert_equal BigDecimal("-160"), entry.amount
    assert_equal "Sell 2.0 shares of IGLDD", entry.name
    assert_in_delta(-3900, entry.amount * entry.entryable.exchange_rate, 0.001)
  end

  test "reimports a misclassified outbound FOP fill as a single cashless transfer" do
    transfer_date = 2.days.ago.to_date
    before_transfer = transfer_date.prev_day
    @account.update!(balance: 225, cash_balance: 100, currency: "GBP")
    @trading212_account.update!(currency: "GBP")
    order = {
      "order" => {
        "status" => "FILLED", "side" => "SELL",
        "instrument" => { "ticker" => "EXAMPLE_GB_EQ", "currency" => "GBP" }
      },
      "fill" => {
        "id" => "fop_out", "quantity" => "-10", "price" => "25",
        "filledAt" => transfer_date.iso8601,
        "walletImpact" => { "currency" => "GBP", "netValue" => "250" }
      }
    }
    @trading212_account.update!(raw_orders_payload: [ order ])
    Trading212Account::ActivitiesProcessor.new(@trading212_account).process
    entry = @account.trades.sole.entry
    entry.update!(notes: "Moved to another broker")
    entry.lock_saved_attributes!
    entry.mark_user_modified!
    entry.trade.update_column(:extra, { "exchange_rate" => 1.2 })

    order["fill"]["type"] = " fop "
    @trading212_account.update!(raw_orders_payload: [ order ])
    assert_no_difference -> { @account.entries.count } do
      2.times do
        assert_equal 1, Trading212Account::ActivitiesProcessor.new(@trading212_account).process[:trades]
      end
      [ nil, "unknown" ].each do |unknown_type|
        order["fill"]["type"] = unknown_type
        @trading212_account.update!(raw_orders_payload: [ order ])
        assert_equal 0, Trading212Account::ActivitiesProcessor.new(@trading212_account).process[:trades]
      end
    end

    entry.reload
    assert_equal 0, entry.amount
    assert_equal "Transfer", entry.trade.investment_activity_label
    assert_match(/\ATransfer out /, entry.name)
    assert_nil entry.trade.exchange_rate
    assert entry.trade.provider_cashless_transfer?

    security = entry.trade.security
    @account.holdings.create!(account_provider: @trading212_account.account_provider, security: security,
                              date: before_transfer, qty: 15, price: 25, amount: 375, currency: "GBP", cost_basis: 10)
    sale = @account.entries.create!(name: "Sale", date: transfer_date, amount: -250, currency: "GBP",
                                    entryable: Trade.new(security: security, qty: -10, price: 25, currency: "GBP",
                                                         investment_activity_label: "Sell"))
    assert_not_nil sale.trade.realized_gain_loss
    assert_nil entry.trade.realized_gain_loss
    sale.destroy!
    @account.holdings.create!(account_provider: @trading212_account.account_provider, security: security,
                              date: Date.current, qty: 5, price: 25, amount: 125, currency: "GBP")
    @account.entries.create!(name: "Current balance", date: Date.current, amount: 225, currency: "GBP",
                             entryable: Valuation.new(kind: "current_anchor"))
    @account.entries.create!(name: "Opening balance", date: before_transfer, amount: 475, currency: "GBP",
                             entryable: Valuation.new(kind: "opening_anchor"))
    security.prices.create!(date: before_transfer, price: 25, currency: "GBP")
    security.prices.create!(date: transfer_date, price: 25, currency: "GBP")

    Balance::Materializer.new(@account, strategy: :reverse).materialize_balances

    dates = [ before_transfer, transfer_date ]
    assert_equal [ 15, 5 ], @account.holdings.where(security: security, date: dates).order(:date).pluck(:qty)
    assert_equal [ 100, 100 ], @account.balances.where(date: dates).order(:date).pluck(:end_cash_balance)
  end

  test "a corrected Trading 212 fill remains a sale on repeated syncs" do
    order = {
      "order" => { "status" => "FILLED", "side" => "SELL",
                   "instrument" => { "ticker" => "AAPL_US_EQ", "currency" => "USD" } },
      "fill" => { "id" => "corrected_fop", "type" => "FOP", "quantity" => "-2", "price" => "100" }
    }
    @trading212_account.update!(raw_orders_payload: [ order ])
    assert_equal 1, Trading212Account::ActivitiesProcessor.new(@trading212_account).process[:trades]
    entry = @account.entries.find_by!(external_id: "trading212_order_corrected_fop")
    entry.update!(notes: "Reviewed", name: "My sale")
    entry.lock_saved_attributes!
    entry.mark_user_modified!

    order["fill"]["type"] = " TRADE "
    @trading212_account.update!(raw_orders_payload: [ order ])
    2.times do
      assert_equal 1, Trading212Account::ActivitiesProcessor.new(@trading212_account).process[:trades]
      entry.reload
      assert_equal(-200, entry.amount)
      assert_equal "Sell", entry.trade.investment_activity_label
      assert entry.trade.disposal?
      assert_equal "Reviewed", entry.notes
      assert_equal "My sale", entry.name
    end
  end

  test "uses the signed fill quantity for a new inbound FOP transfer" do
    @trading212_account.update!(
      raw_orders_payload: [ {
        "order" => {
          "status" => "FILLED",
          "instrument" => { "ticker" => "AAPL_US_EQ", "currency" => "EUR" },
          "filledValue" => "250"
        },
        "fill" => {
          "id" => "fop_in", "type" => "FOP", "quantity" => "10", "price" => "25",
          "filledAt" => Date.current.iso8601
        }
      } ]
    )

    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.trades.sole.entry
    assert_equal 0, entry.amount
    assert_nil entry.trade.exchange_rate
    assert_equal "Transfer", entry.trade.investment_activity_label
    assert_equal 10, entry.trade.qty
    assert_match(/\ATransfer in /, entry.name)
    cache = Balance::SyncCache.new(@account)
    assert_equal entry.id, cache.entries.sole.id
    assert_equal 0, cache.entries.sole.amount
    assert_equal 0, cache.unconvertible_entry_count
  end

  test "stores a pence-quoted fill in pounds" do
    @account.update!(currency: "CZK")
    @trading212_account.update!(
      currency: "CZK",
      raw_orders_payload: [
        {
          "order" => {
            "id" => "order_gbx",
            "status" => "FILLED",
            "side" => "BUY",
            "currency" => "CZK",
            "instrument" => { "ticker" => "SGLNl_EQ", "name" => "iShares Physical Gold", "currency" => "GBX" }
          },
          "fill" => {
            "id" => "fill_gbx",
            "quantity" => 0.5,
            "price" => 5000.0,
            "filledAt" => "2026-03-10T15:05:50.000Z",
            "walletImpact" => { "currency" => "CZK", "netValue" => 750.0, "fxRate" => 3.5469545 }
          }
        }
      ]
    )

    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.entries.find_by(external_id: "trading212_order_fill_gbx")
    assert_equal "GBP", entry.currency
    assert_equal BigDecimal("25"), entry.amount
    assert_equal BigDecimal("50"), entry.entryable.price
    assert_in_delta 750, entry.amount * entry.entryable.exchange_rate, 0.001
  end

  test "books the wallet amount without a rate when the instrument is in the account currency" do
    @trading212_account.update!(
      raw_orders_payload: [
        {
          "order" => {
            "id" => "order_same_ccy",
            "status" => "FILLED",
            "side" => "BUY",
            "currency" => "USD",
            "instrument" => { "ticker" => "AAPL_US_EQ", "name" => "Apple", "currency" => "USD" }
          },
          "fill" => {
            "id" => "fill_same_ccy",
            "quantity" => 10,
            "price" => 175.0,
            "filledAt" => "2024-06-15T10:30:00Z",
            "walletImpact" => { "currency" => "USD", "netValue" => 1751.5 }
          }
        }
      ]
    )

    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.entries.find_by(external_id: "trading212_order_fill_same_ccy")
    assert_equal BigDecimal("1751.5"), entry.amount
    assert_nil entry.entryable.exchange_rate
  end

  test "skips non-filled orders" do
    @trading212_account.update!(
      raw_orders_payload: [
        {
          "order" => {
            "id" => "order_003",
            "status" => "PENDING",
            "side" => "BUY",
            "instrument" => { "ticker" => "MSFT_US_EQ", "name" => "Microsoft" },
            "filledValue" => "400.00",
            "createdAt" => "2024-06-15T10:30:00Z"
          },
          "fill" => {
            "id" => "fill_003",
            "quantity" => "1",
            "price" => "400.00"
          }
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 0, result[:trades]
  end

  test "uses order id as external_id when fill id is absent" do
    @trading212_account.update!(
      raw_orders_payload: [
        {
          "order" => {
            "id" => "order_005",
            "status" => "FILLED",
            "side" => "BUY",
            "instrument" => { "ticker" => "MSFT_US_EQ", "name" => "Microsoft" },
            "filledValue" => "400.00",
            "createdAt" => "2024-06-15T10:30:00Z"
          },
          "fill" => {
            "quantity" => "1",
            "price" => "400.00",
            "filledAt" => "2024-06-15T10:30:00Z"
          }
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:trades]
    entry = @account.entries.find_by(external_id: "trading212_order_order_005")
    assert_not_nil entry
  end

  # === process dividends ===

  test "processes dividend as a cash transaction" do
    @trading212_account.update!(
      raw_dividends_payload: [
        {
          "reference" => "div_001",
          "ticker" => "AAPL_US_EQ",
          "amount" => "25.00",
          "paidOn" => "2024-06-15",
          "quantity" => "50",
          "grossAmountPerShare" => "0.50",
          "type" => "ORDINARY"
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:dividends]
    entry = @account.entries.find_by(external_id: "trading212_dividend_div_001")
    assert_not_nil entry
    assert_equal "Transaction", entry.entryable_type
    assert_equal "Dividend", entry.entryable.investment_activity_label
    # Dividends are negative in Sure (inflow)
    assert entry.amount.negative?
  end

  test "books a dividend in the currency Trading 212 reports" do
    @trading212_account.update!(
      raw_dividends_payload: [
        { "reference" => "div_eur", "amount" => "1.23", "currency" => "EUR", "paidOn" => "2024-06-15" }
      ]
    )

    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.entries.find_by(external_id: "trading212_dividend_div_eur")
    assert_equal "EUR", entry.currency
    assert_equal BigDecimal("-1.23"), entry.amount
  end

  test "skips dividend with blank reference" do
    @trading212_account.update!(
      raw_dividends_payload: [
        {
          "ticker" => "AAPL_US_EQ",
          "amount" => "25.00",
          "paidOn" => "2024-06-15"
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 0, result[:dividends]
  end

  test "skips dividend with zero or nil amount" do
    @trading212_account.update!(
      raw_dividends_payload: [
        { "reference" => "div_zero", "amount" => "0", "paidOn" => "2024-06-15" },
        { "reference" => "div_nil", "amount" => nil, "paidOn" => "2024-06-15" }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 0, result[:dividends]
  end

  # === process cash transactions ===

  test "processes DEPOSIT as Contribution" do
    @trading212_account.update!(
      raw_transactions_payload: [
        {
          "reference" => "txn_001",
          "type" => "DEPOSIT",
          "amount" => "1000.00",
          "dateTime" => "2024-06-15T10:00:00Z"
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:transactions]
    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_001")
    assert_not_nil entry
    assert_equal "Contribution", entry.entryable.investment_activity_label
    # Deposits are negative in Sure (inflow)
    assert entry.amount.negative?
  end

  test "processes WITHDRAW as Withdrawal" do
    @trading212_account.update!(
      raw_transactions_payload: [
        {
          "reference" => "txn_002",
          "type" => "WITHDRAW",
          "amount" => "500.00",
          "dateTime" => "2024-06-15T10:00:00Z"
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:transactions]
    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_002")
    assert_equal "Withdrawal", entry.entryable.investment_activity_label
    assert entry.amount.positive?
  end

  test "processes INTEREST as Interest" do
    @trading212_account.update!(
      raw_transactions_payload: [
        {
          "reference" => "txn_003",
          "type" => "INTEREST",
          "amount" => "5.00",
          "dateTime" => "2024-06-15T10:00:00Z"
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:transactions]
    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_003")
    assert_equal "Interest", entry.entryable.investment_activity_label
  end

  test "processes INTEREST_ON_FREE_CASH as Interest" do
    @trading212_account.update!(
      raw_transactions_payload: [
        {
          "reference" => "txn_003_free_cash",
          "type" => "INTEREST_ON_FREE_CASH",
          "amount" => "0.03",
          "currency" => "EUR",
          "dateTime" => "2026-09-09T01:13:26.766Z"
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:transactions]
    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_003_free_cash")
    assert_not_nil entry
    assert_equal "Interest", entry.entryable.investment_activity_label
    assert entry.amount.negative?
  end

  test "books a cash transaction in the currency Trading 212 reports" do
    @trading212_account.update!(
      raw_transactions_payload: [
        {
          "reference" => "txn_eur_interest",
          "type" => "INTEREST_ON_FREE_CASH",
          "amount" => "0.42",
          "currency" => "EUR",
          "dateTime" => "2026-09-09T01:13:26.766Z"
        }
      ]
    )

    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_eur_interest")
    assert_equal "USD", @trading212_account.currency
    assert_equal "EUR", entry.currency
    assert_equal BigDecimal("-0.42"), entry.amount
    assert_equal "EUR", entry.entryable.extra.dig("trading212", "currency")
  end

  test "books a cash transaction without a currency in the account currency" do
    @trading212_account.update!(
      raw_transactions_payload: [
        { "reference" => "txn_no_ccy", "type" => "DEPOSIT", "amount" => "100.00", "dateTime" => "2024-06-15T10:00:00Z" }
      ]
    )

    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_no_ccy")
    assert_equal @trading212_account.currency, entry.currency
    assert_equal BigDecimal("-100"), entry.amount
  end

  test "drops a stale cash currency when a later sync omits it" do
    eur_item = {
      "reference" => "txn_ccy_dropped",
      "type" => "INTEREST_ON_FREE_CASH",
      "amount" => "0.42",
      "currency" => "EUR",
      "dateTime" => "2026-09-09T01:13:26.766Z"
    }
    @trading212_account.update!(raw_transactions_payload: [ eur_item ])
    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    @trading212_account.update!(raw_transactions_payload: [ eur_item.except("currency") ])
    Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_ccy_dropped")
    assert_equal "USD", entry.currency
    assert_not entry.entryable.extra["trading212"].key?("currency")
  end

  test "processes LENDING_INTEREST as Interest" do
    @trading212_account.update!(
      raw_transactions_payload: [
        {
          "reference" => "txn_lending",
          "type" => "LENDING_INTEREST",
          "amount" => "0.04",
          "dateTime" => "2026-10-06T03:58:08.084Z"
        }
      ]
    )

    result = Trading212Account::ActivitiesProcessor.new(@trading212_account).process

    assert_equal 1, result[:transactions]
    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_lending")
    assert_equal "Interest", entry.entryable.investment_activity_label
    assert entry.amount.negative?
  end

  test "processes FEE as Fee" do
    @trading212_account.update!(
      raw_transactions_payload: [
        {
          "reference" => "txn_004",
          "type" => "FEE",
          "amount" => "2.50",
          "dateTime" => "2024-06-15T10:00:00Z"
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 1, result[:transactions]
    entry = @account.entries.find_by(external_id: "trading212_transaction_txn_004")
    assert_equal "Fee", entry.entryable.investment_activity_label
  end

  test "skips transaction with blank reference" do
    @trading212_account.update!(
      raw_transactions_payload: [
        {
          "type" => "DEPOSIT",
          "amount" => "100.00",
          "dateTime" => "2024-06-15T10:00:00Z"
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 0, result[:transactions]
  end

  test "skips transaction with zero amount" do
    @trading212_account.update!(
      raw_transactions_payload: [
        { "reference" => "txn_zero", "type" => "DEPOSIT", "amount" => "0", "dateTime" => "2024-06-15T10:00:00Z" }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 0, result[:transactions]
  end

  # === idempotency ===

  test "processor is idempotent - does not duplicate entries" do
    @trading212_account.update!(
      raw_orders_payload: [
        {
          "order" => {
            "id" => "order_idempotent",
            "status" => "FILLED",
            "side" => "BUY",
            "instrument" => { "ticker" => "AAPL_US_EQ", "name" => "Apple" },
            "filledValue" => "1750.00",
            "createdAt" => "2024-06-15T10:30:00Z"
          },
          "fill" => {
            "id" => "fill_idempotent",
            "quantity" => "10",
            "price" => "175.00"
          }
        }
      ],
      raw_dividends_payload: [
        { "reference" => "div_idempotent", "amount" => "10.00", "paidOn" => "2024-06-15" }
      ],
      raw_transactions_payload: [
        { "reference" => "txn_idempotent", "type" => "DEPOSIT", "amount" => "100.00", "dateTime" => "2024-06-15T10:00:00Z" }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    first_result = processor.process
    second_result = processor.process

    assert_equal first_result, second_result
    assert_equal 1, @account.entries.where(external_id: "trading212_order_fill_idempotent").count
    assert_equal 1, @account.entries.where(external_id: "trading212_dividend_div_idempotent").count
    assert_equal 1, @account.entries.where(external_id: "trading212_transaction_txn_idempotent").count
  end

  # === process returns early without account ===

  test "returns zero counts when no account linked" do
    @trading212_account.account_provider.destroy!

    @trading212_account.update!(
      raw_orders_payload: [
        {
          "order" => { "id" => "o1", "status" => "FILLED", "side" => "BUY",
                       "instrument" => { "ticker" => "AAPL_US_EQ", "name" => "Apple" } },
          "fill" => { "quantity" => "10", "price" => "175.00" }
        }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal({ trades: 0, dividends: 0, transactions: 0 }, result)
  end

  # === combined results ===

  test "returns combined stats for all activity types" do
    @trading212_account.update!(
      raw_orders_payload: [
        {
          "order" => { "id" => "o1", "status" => "FILLED", "side" => "BUY",
                       "instrument" => { "ticker" => "AAPL_US_EQ", "name" => "Apple" } },
          "fill" => { "id" => "f1", "quantity" => "10", "price" => "175.00", "filledAt" => "2024-06-15T10:30:00Z" }
        },
        {
          "order" => { "id" => "o2", "status" => "FILLED", "side" => "SELL",
                       "instrument" => { "ticker" => "TSLA_US_EQ", "name" => "Tesla" } },
          "fill" => { "id" => "f2", "quantity" => "5", "price" => "250.00", "filledAt" => "2024-06-15T11:00:00Z" }
        }
      ],
      raw_dividends_payload: [
        { "reference" => "d1", "amount" => "10.00", "paidOn" => "2024-06-15" }
      ],
      raw_transactions_payload: [
        { "reference" => "t1", "type" => "DEPOSIT", "amount" => "1000.00", "dateTime" => "2024-06-15T10:00:00Z" },
        { "reference" => "t2", "type" => "FEE", "amount" => "2.00", "dateTime" => "2024-06-15T10:00:00Z" }
      ]
    )

    processor = Trading212Account::ActivitiesProcessor.new(@trading212_account)
    result = processor.process

    assert_equal 2, result[:trades]
    assert_equal 1, result[:dividends]
    assert_equal 2, result[:transactions]
  end
end
