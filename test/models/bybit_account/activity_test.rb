# frozen_string_literal: true

require "test_helper"

class BybitAccount::ActivityTest < ActiveSupport::TestCase
  T0 = Time.zone.parse("2025-03-01 10:00:00")

  setup do
    @bybit_account = bybit_accounts(:one)
  end

  test "a buy receives the base net of a base-coin fee and gives the quote" do
    swap = only_event(executions: [ execution("e1", side: "Buy", qty: "2", value: "10", fee: "0.002", fee_coin: "ALT") ])

    assert_equal "bybit_exec_e1", swap.id
    assert_equal [ "USDT", 10.to_d, "ALT", "1.998".to_d ], [ swap.give_coin, swap.give_qty, swap.get_coin, swap.get_qty ]
    assert_equal T0, swap.time
  end

  test "a sell receives the quote net of a quote-coin fee" do
    swap = only_event(executions: [ execution("e1", side: "Sell", qty: "2", value: "10", fee: "0.01", fee_coin: "USDT") ])

    assert_equal [ "ALT", 2.to_d, "USDT", "9.99".to_d ], [ swap.give_coin, swap.give_qty, swap.get_coin, swap.get_qty ]
  end

  test "a fee in a third coin is a movement of its own" do
    events = activity(executions: [ execution("e1", side: "Buy", qty: "2", value: "10", fee: "0.5", fee_coin: "MNT") ]).events

    swap, fee = events
    assert_equal 2.to_d, swap.get_qty
    assert_equal [ "bybit_exec_e1_fee", "MNT", "0.5".to_d ], [ fee.id, fee.coin, fee.qty ]
  end

  test "splits a delisted symbol the instrument list no longer has" do
    @bybit_account.update!(raw_payload: { "instruments" => {} })
    swap = only_event(executions: [ execution("e1", symbol: "OLDCOINUSDT") ])

    assert_equal [ "USDT", "OLDCOIN" ], [ swap.give_coin, swap.get_coin ]
  end

  test "an execution whose symbol cannot be split is skipped" do
    assert_empty activity(executions: [ execution("e1", symbol: "MYSTERY") ]).events
  end

  test "converts swap the from coin for the to coin" do
    swap = only_event(converts: [ { "exchangeTxId" => "c1", "fromCoin" => "ftm", "toCoin" => "S", "fromAmount" => "100", "toAmount" => "100",
                                    "exchangeStatus" => "success", "createdAt" => ms(T0) } ])

    assert_equal [ "bybit_convert_c1", "FTM", 100.to_d, "S", 100.to_d ], [ swap.id, swap.give_coin, swap.give_qty, swap.get_coin, swap.get_qty ]
  end

  test "only credited deposits and successful withdrawals move units" do
    events = activity(
      deposits: [ deposit("d1", status: 3), deposit("d2", status: 1), deposit("d3", status: 70_012), deposit("d4", status: 70_011) ],
      internal_deposits: [ { "id" => "i1", "coin" => "ALT", "amount" => "1", "status" => 2, "createdTime" => (T0.to_i).to_s },
                           { "id" => "i2", "coin" => "ALT", "amount" => "1", "status" => 3, "createdTime" => (T0.to_i).to_s } ],
      withdrawals: [ withdrawal("w1", status: "success"), withdrawal("w2", status: "CancelByUser") ]
    ).events

    assert_equal %w[bybit_deposit_d1 bybit_deposit_d3 bybit_internal_deposit_i1 bybit_withdrawal_w1 bybit_withdrawal_w1_fee].sort, events.map(&:id).sort
    assert_equal T0, events.find { |event| event.id == "bybit_internal_deposit_i1" }.time, "seconds are read as seconds"
  end

  test "a withdrawal keeps the amount sent and charges its fee separately" do
    withdrawal_event, fee = activity(withdrawals: [ withdrawal("w1", status: "success") ]).events.sort_by(&:id)

    assert_equal [ :out, 5.to_d ], [ withdrawal_event.direction, withdrawal_event.qty ]
    assert_equal [ "ALT", "0.1".to_d ], [ fee.coin, fee.qty ]
  end

  private

    def activity(**histories)
      @bybit_account.update!(raw_transactions_payload: histories.transform_keys(&:to_s).transform_values { |rows| rows.index_by { |row| row["execId"] || row["exchangeTxId"] || row["withdrawId"] || row["id"] } })
      BybitAccount::Activity.new(@bybit_account.reload)
    end

    def only_event(**histories)
      events = activity(**histories).events
      assert_equal 1, events.size
      events.first
    end

    def ms(time)
      (time.to_f * 1000).to_i.to_s
    end

    def execution(id, side: "Buy", symbol: "ALTUSDT", qty: "1", value: "1", fee: "0", fee_coin: "ALT")
      { "execId" => id, "symbol" => symbol, "side" => side, "execQty" => qty, "execValue" => value, "execFee" => fee,
        "feeCurrency" => fee_coin, "execTime" => ms(T0) }
    end

    def deposit(id, status:)
      { "id" => id, "coin" => "ALT", "amount" => "3", "status" => status, "successAt" => ms(T0) }
    end

    def withdrawal(id, status:)
      { "withdrawId" => id, "coin" => "ALT", "amount" => "5", "withdrawFee" => "0.1", "status" => status, "createTime" => ms(T0), "updateTime" => ms(T0) }
    end
end
