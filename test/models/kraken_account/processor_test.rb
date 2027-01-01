# frozen_string_literal: true

require "test_helper"

class KrakenAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "USD")
    @item = KrakenItem.create!(family: @family, name: "Kraken", api_key: "k", api_secret: "s")
    @kraken_account = @item.kraken_accounts.create!(
      name: "Kraken",
      account_id: "combined",
      account_type: "combined",
      currency: "USD",
      current_balance: 1000,
      raw_payload: {
        "asset_metadata" => {
          "XXBT" => { "altname" => "XBT" },
          "ZUSD" => { "altname" => "USD" }
        },
        "pair_metadata" => {
          "XXBTZUSD" => { "altname" => "XBTUSD", "base" => "XXBT", "quote" => "ZUSD" }
        }
      },
      raw_transactions_payload: {
        "trades" => {
          "buy_tx" => trade_payload("buy", "0.001", "50.00", "0.10"),
          "sell_tx" => trade_payload("sell", "0.002", "120.00", "0.20")
        }
      }
    )
    @account = Account.create!(
      family: @family,
      name: "Kraken",
      balance: 0,
      currency: "USD",
      accountable: Crypto.create!(subtype: "exchange")
    )
    AccountProvider.create!(account: @account, provider: @kraken_account)
    @security = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XKRA", offline: true)
    KrakenAccount::SecurityResolver.stubs(:resolve).returns(@security)
    KrakenAccount::HoldingsProcessor.any_instance.stubs(:process).returns(nil)
  end

  test "drops a past snapshot overtaken by a trade once the trade is imported" do
    yesterday = Date.current - 1
    traded_at = yesterday.in_time_zone + 15.hours
    @kraken_account.update!(raw_transactions_payload: { "trades" => {
      "buy_tx" => trade_payload("buy", "0.001", "50.00", "0.10").merge("time" => traded_at.to_f)
    } })
    snapshot = @account.holdings.create!(
      security: @security, qty: 0.5, amount: 25_000, currency: "USD", date: yesterday, price: 50_000,
      external_id: "kraken_BTC_spot_#{yesterday}", account_provider_id: @account.account_providers.first.id
    )
    snapshot.update_columns(updated_at: yesterday.in_time_zone + 2.hours)

    KrakenAccount::Processor.new(@kraken_account).process

    assert @account.entries.exists?(external_id: "kraken_trade_buy_tx")
    assert_not Holding.exists?(snapshot.id)
  end

  # Sure stores positive = money out. A buy spends cash, so its entry amount is
  # positive; a sell returns cash, so its amount is negative. That is also what
  # `qty * price` yields once qty carries its own sign, which it already did.
  test "imports buy and sell spot fills as trade entries" do
    assert_difference -> { @account.entries.where(source: "kraken").count }, 2 do
      KrakenAccount::Processor.new(@kraken_account).process
    end

    buy = @account.entries.find_by!(external_id: "kraken_trade_buy_tx", source: "kraken")
    assert_equal 50.to_d, buy.amount
    assert_equal "USD", buy.currency
    assert_equal 0.001.to_d, buy.trade.qty
    assert_equal 50_000.to_d, buy.trade.price
    assert_equal 0.10.to_d, buy.trade.fee
    assert_equal "Buy", buy.trade.investment_activity_label

    sell = @account.entries.find_by!(external_id: "kraken_trade_sell_tx", source: "kraken")
    assert_equal(-120.to_d, sell.amount)
    assert_equal(-0.002.to_d, sell.trade.qty)
    assert_equal 0.20.to_d, sell.trade.fee
    assert_equal "Sell", sell.trade.investment_activity_label
  end

  # The bug this guards against: the entry amount agreed with neither the trade
  # direction nor `qty * price`, so a buy read as an inflow and a sell as an
  # outflow. Balances are derived by walking back from today, so the error did
  # not cancel out -- it accumulated across the whole history.
  #
  # The magnitude is Kraken's `cost`, the fill's actual cash figure, which can
  # differ from `vol * price` by rounding; only the sign is derived.
  test "a trade entry amount carries the sign of its quantity and the magnitude of its cost" do
    KrakenAccount::Processor.new(@kraken_account).process

    @account.entries.where(source: "kraken").each do |entry|
      trade = entry.trade
      txid = entry.external_id.delete_prefix("kraken_trade_")
      cost = @kraken_account.raw_transactions_payload.dig("trades", txid, "cost").to_d

      assert_equal trade.qty.positive?, entry.amount.positive?,
        "#{entry.external_id}: a buy is money out, a sell money in"
      assert_equal cost, entry.amount.abs, "#{entry.external_id}: the magnitude is the reported cost"
    end
  end

  # ---------------------------------------------------------------------------
  # the ledger is the source of truth for what actually moved
  # ---------------------------------------------------------------------------

  # `vol` is gross. When Kraken takes the fee in the base asset -- an order-level
  # choice it makes per fill -- fewer units arrive, and TradesHistory cannot say
  # so: it reports every fee converted to the quote currency, with no
  # fee-currency field. The ledger nets it, because Kraken applies
  # `balance = previous + amount - fee` there.
  test "takes a buy's quantity from the ledger, net of a base-asset fee" do
    set_ledgers(
      "l1" => ledger_row("buy_tx", "XXBT", amount: "0.00100000", fee: "0.00000200"),
      "l2" => ledger_row("buy_tx", "ZUSD", amount: "-50.00", fee: "0.00")
    )

    KrakenAccount::Processor.new(@kraken_account).process

    buy = @account.entries.find_by!(external_id: "kraken_trade_buy_tx", source: "kraken")
    assert_equal 0.000998.to_d, buy.trade.qty
  end

  # `cost` is what the fill was worth, not what left the account: a fee charged
  # in the quote currency comes out on top of it.
  test "takes a sell's cash movement from the ledger, net of a quote-currency fee" do
    set_ledgers(
      "l3" => ledger_row("sell_tx", "XXBT", amount: "-0.00200000", fee: "0.00000000"),
      "l4" => ledger_row("sell_tx", "ZUSD", amount: "120.00", fee: "0.20")
    )

    KrakenAccount::Processor.new(@kraken_account).process

    sell = @account.entries.find_by!(external_id: "kraken_trade_sell_tx", source: "kraken")
    assert_equal(-119.80.to_d, sell.amount)
  end

  test "falls back to the reported volume and cost when the trade has no ledger rows" do
    KrakenAccount::Processor.new(@kraken_account).process

    buy = @account.entries.find_by!(external_id: "kraken_trade_buy_tx", source: "kraken")
    assert_equal 0.001.to_d, buy.trade.qty
    assert_equal 50.to_d, buy.amount
  end

  # A trade imported before the ledger permission was granted holds the gross
  # `vol` and `cost`. When its rows arrive, the next sync corrects it rather
  # than skipping it as already imported.
  test "corrects a trade imported without ledger rows once they arrive" do
    KrakenAccount::Processor.new(@kraken_account).process
    buy = @account.entries.find_by!(external_id: "kraken_trade_buy_tx", source: "kraken")
    assert_equal 0.001.to_d, buy.trade.qty

    set_ledgers(
      "l1" => ledger_row("buy_tx", "XXBT", amount: "0.00100000", fee: "0.00000200"),
      "l2" => ledger_row("buy_tx", "ZUSD", amount: "-50.00", fee: "0.10")
    )
    KrakenAccount::Processor.new(@kraken_account).process

    buy.reload
    assert_equal 0.000998.to_d, buy.trade.reload.qty
    assert_equal 50.10.to_d, buy.amount

    assert_no_changes -> { buy.reload.updated_at } do
      KrakenAccount::Processor.new(@kraken_account).process
    end
  end

  test "leaves a trade the user edited alone when its ledger rows arrive" do
    KrakenAccount::Processor.new(@kraken_account).process
    buy = @account.entries.find_by!(external_id: "kraken_trade_buy_tx", source: "kraken")
    buy.update!(user_modified: true)

    set_ledgers(
      "l1" => ledger_row("buy_tx", "XXBT", amount: "0.00100000", fee: "0.00000200"),
      "l2" => ledger_row("buy_tx", "ZUSD", amount: "-50.00", fee: "0.10")
    )
    KrakenAccount::Processor.new(@kraken_account).process

    assert_equal 0.001.to_d, buy.trade.reload.qty
    assert_equal 50.to_d, buy.reload.amount
  end

  # A fill whose units all went on its fee nets to zero in the ledger. That is
  # the ledger's answer, not a missing row: the cash still left the account.
  test "records a buy whose whole quantity went on the fee" do
    set_ledgers(
      "l1" => ledger_row("buy_tx", "XXBT", amount: "0.00100000", fee: "0.00100000"),
      "l2" => ledger_row("buy_tx", "ZUSD", amount: "-50.00", fee: "0.00")
    )

    KrakenAccount::Processor.new(@kraken_account).process

    buy = @account.entries.find_by!(external_id: "kraken_trade_buy_tx", source: "kraken")
    assert_equal 0.to_d, buy.trade.qty
    assert_equal 50.to_d, buy.amount
  end

  # `entries.amount` keeps four decimals and a ledger can carry eight. Compared
  # unrounded, the stored figure would never match, and every sync would take
  # the update path for a trade that has not changed.
  test "rounds ledger cash to the stored precision and leaves it alone afterwards" do
    set_ledgers(
      "l1" => ledger_row("buy_tx", "XXBT", amount: "0.00100000", fee: "0.00000000"),
      "l2" => ledger_row("buy_tx", "ZUSD", amount: "-50.00123456", fee: "0.00000000")
    )
    KrakenAccount::Processor.new(@kraken_account).process

    buy = @account.entries.find_by!(external_id: "kraken_trade_buy_tx", source: "kraken")
    assert_equal 50.0012.to_d, buy.amount

    Entry.any_instance.expects(:update!).never
    KrakenAccount::Processor.new(@kraken_account).process
  end

  # Each row is right on its own: a fee taken in the base asset leaves the quote
  # row equal to `cost`, so taking the quantity before the cash row arrives
  # makes the trade no less correct. The half-ledger trade is logged for support,
  # once, when it is written.
  test "corrects the quantity from a base row alone and logs the missing quote row" do
    KrakenAccount::Processor.new(@kraken_account).process
    buy = @account.entries.find_by!(external_id: "kraken_trade_buy_tx", source: "kraken")

    set_ledgers("l1" => ledger_row("buy_tx", "XXBT", amount: "0.00100000", fee: "0.00000200"))

    assert_difference -> { DebugLogEntry.where(provider_key: "kraken").count }, 1 do
      KrakenAccount::Processor.new(@kraken_account).process
    end
    assert_equal 0.000998.to_d, buy.trade.reload.qty
    assert_equal 50.to_d, buy.reload.amount

    assert_no_difference -> { DebugLogEntry.where(provider_key: "kraken").count } do
      KrakenAccount::Processor.new(@kraken_account).process
    end
  end

  # A repeat sync can carry thousands of fills. Their entries and trades load
  # in one go rather than in two queries per fill.
  test "loads the existing trades once, not once per fill" do
    KrakenAccount::Processor.new(@kraken_account).process

    queries = capture_sql_queries { KrakenAccount::Processor.new(@kraken_account).send(:process_trades) }

    assert_equal 1, queries.count { |sql| sql.include?('FROM "entries"') }
    assert_equal 1, queries.count { |sql| sql.include?('FROM "trades"') }
  end

  # The entry uniqueness check would stop a duplicate, but each trade would then
  # fail its insert and log an error on every pass after the first.
  test "a second pass of the same processor sees the trades the first one imported" do
    processor = KrakenAccount::Processor.new(@kraken_account)
    processor.send(:process_trades)

    Rails.logger.expects(:error).never
    assert_no_difference -> { @account.entries.where(source: "kraken").count } do
      processor.send(:process_trades)
    end
  end

  test "trade import is idempotent by txid" do
    assert_difference -> { @account.entries.where(source: "kraken").count }, 2 do
      KrakenAccount::Processor.new(@kraken_account).process
    end

    assert_no_difference -> { @account.entries.where(source: "kraken").count } do
      KrakenAccount::Processor.new(@kraken_account).process
    end
  end

  test "updates linked crypto account balance without cash balance" do
    KrakenAccount::Processor.new(@kraken_account).process

    @account.reload
    assert_equal 1000.to_d, @account.balance
    assert_equal 0.to_d, @account.cash_balance
    assert_equal "USD", @account.currency
  end

  # The account is created, and anchored two years back, before any history
  # is imported. A ledger older than that then starts before its own opening
  # balance, and the reverse calculator pins the balance to the anchor and
  # derives every earlier day from it with the flows running the wrong way.
  test "moves the opening anchor before the first imported entry" do
    old_trade = trade_payload("buy", "0.001", "50.00", "0.10").merge("time" => 3.years.ago.to_f)
    kraken_account = @item.kraken_accounts.create!(
      name: "Kraken (old)", account_id: "old", account_type: "combined", currency: "USD", current_balance: 50,
      raw_payload: @kraken_account.raw_payload,
      raw_transactions_payload: { "trades" => { "old_tx" => old_trade } }
    )
    account = Account.create_from_kraken_account(kraken_account)
    AccountProvider.create!(account: account, provider: kraken_account)
    assert_equal 2.years.ago.to_date, account.opening_anchor_date

    KrakenAccount::Processor.new(kraken_account).process

    # A fresh instance: the manager memoises the anchor it last read.
    account = Account.find(account.id)
    assert account.entries.exists?(external_id: "kraken_trade_old_tx"), "the old trade must have been imported"
    assert_equal 3.years.ago.to_date.prev_day, account.opening_anchor_date
    assert_equal 0, account.opening_anchor_balance
  end

  # A reconciliation older than the first trade is still an entry, so the date
  # the anchor moves to has to clear it too -- the manager validates against
  # every entry, not just the ones that are not valuations.
  test "moves the opening anchor before an older valuation too" do
    old_trade = trade_payload("buy", "0.001", "50.00", "0.10").merge("time" => 3.years.ago.to_f)
    kraken_account = @item.kraken_accounts.create!(
      name: "Kraken (valuation)", account_id: "val", account_type: "combined", currency: "USD", current_balance: 50,
      raw_payload: @kraken_account.raw_payload,
      raw_transactions_payload: { "trades" => { "old_tx" => old_trade } }
    )
    account = Account.create_from_kraken_account(kraken_account)
    AccountProvider.create!(account: account, provider: kraken_account)
    account.entries.create!(
      date: 4.years.ago.to_date,
      name: "Balance update",
      amount: 0,
      currency: account.currency,
      entryable: Valuation.new(kind: "reconciliation")
    )

    KrakenAccount::Processor.new(kraken_account).process

    # A fresh instance: the manager memoises the anchor it last read.
    account = Account.find(account.id)
    assert_equal 4.years.ago.to_date.prev_day, account.opening_anchor_date
    assert_equal 0, account.opening_anchor_balance
  end

  # A manual account linked to the exchange later may carry an anchor somebody
  # entered: "this much, on this day". Moving it would change what it says.
  test "leaves an opening anchor with a balance where it is" do
    old_trade = trade_payload("buy", "0.001", "50.00", "0.10").merge("time" => 3.years.ago.to_f)
    kraken_account = @item.kraken_accounts.create!(
      name: "Kraken (linked)", account_id: "linked", account_type: "combined", currency: "USD", current_balance: 50,
      raw_payload: @kraken_account.raw_payload,
      raw_transactions_payload: { "trades" => { "old_tx" => old_trade } }
    )
    account = Account.create_from_kraken_account(kraken_account)
    AccountProvider.create!(account: account, provider: kraken_account)
    account.set_opening_anchor_balance(balance: 250, date: 2.years.ago.to_date)

    KrakenAccount::Processor.new(kraken_account).process

    account = Account.find(account.id)
    assert_equal 2.years.ago.to_date, account.opening_anchor_date
    assert_equal 250, account.opening_anchor_balance
  end

  test "resolves a slash-form pair via wsname metadata and finds its ledger quantity" do
    paxg = Security.create!(ticker: "CRYPTO:PAXG", name: "PAXG", exchange_operating_mic: "XKRA", offline: true)
    @kraken_account.update!(
      raw_payload: {
        "asset_metadata" => {
          "PAXG" => { "altname" => "PAXG" },
          "USDC" => { "altname" => "USDC" }
        },
        "pair_metadata" => {
          "PAXGUSDC" => { "altname" => "PAXGUSDC", "wsname" => "PAXG/USDC", "base" => "PAXG", "quote" => "USDC" }
        }
      },
      raw_transactions_payload: {
        "trades" => {
          "paxg_tx" => trade_payload("buy", "1.0", "2600.00", "5.20", pair: "PAXG/USDC")
        },
        "ledgers" => {
          "l1" => ledger_row("paxg_tx", "PAXG", amount: "1.00000000", fee: "0.00200000"),
          "l2" => ledger_row("paxg_tx", "USDC", amount: "-2600.00", fee: "0.00")
        }
      }
    )
    KrakenAccount::SecurityResolver.expects(:resolve).with("PAXG").returns(paxg)

    KrakenAccount::Processor.new(@kraken_account).process

    buy = @account.entries.find_by!(external_id: "kraken_trade_paxg_tx", source: "kraken")
    assert_equal paxg, buy.trade.security
    assert_equal "Buy 0.998 PAXG", buy.name
    assert_equal "USDC", buy.currency
    assert_equal 0.998.to_d, buy.trade.qty
    assert_equal 2600.to_d, buy.amount
  end

  test "resolves key, altname, and wsname pair forms identically" do
    @kraken_account.update!(
      raw_payload: {
        "asset_metadata" => {
          "XXBT" => { "altname" => "XBT" },
          "ZUSD" => { "altname" => "USD" }
        },
        "pair_metadata" => {
          "XXBTZUSD" => { "altname" => "XBTUSD", "wsname" => "XBT/USD", "base" => "XXBT", "quote" => "ZUSD" }
        }
      },
      raw_transactions_payload: {
        "trades" => {
          "key_tx" => trade_payload("buy", "0.001", "50.00", "0.10", pair: "XXBTZUSD"),
          "alt_tx" => trade_payload("buy", "0.001", "50.00", "0.10", pair: "XBTUSD"),
          "ws_tx" => trade_payload("buy", "0.001", "50.00", "0.10", pair: "XBT/USD")
        }
      }
    )
    KrakenAccount::SecurityResolver.expects(:resolve).with("BTC").times(3).returns(@security)

    KrakenAccount::Processor.new(@kraken_account).process

    %w[key_tx alt_tx ws_tx].each do |txid|
      entry = @account.entries.find_by!(external_id: "kraken_trade_#{txid}", source: "kraken")
      assert_equal "Buy 0.001 BTC", entry.name
      assert_equal "USD", entry.currency
      assert_equal @security, entry.trade.security
    end
  end

  test "splits and normalizes slash-form pairs when pair metadata is absent" do
    paxg = Security.create!(ticker: "CRYPTO:PAXG", name: "PAXG", exchange_operating_mic: "XKRA", offline: true)
    @kraken_account.update!(
      raw_payload: {
        "asset_metadata" => {},
        "pair_metadata" => {}
      },
      raw_transactions_payload: {
        "trades" => {
          "paxg_tx" => trade_payload("buy", "1.0", "2600.00", "5.20", pair: "PAXG/USDC"),
          "btc_tx" => trade_payload("buy", "0.001", "50.00", "0.10", pair: "XBT/USD")
        },
        "ledgers" => {
          "l1" => ledger_row("paxg_tx", "PAXG", amount: "1.00000000", fee: "0.00200000"),
          "l2" => ledger_row("paxg_tx", "USDC", amount: "-2600.00", fee: "0.00")
        }
      }
    )
    KrakenAccount::SecurityResolver.expects(:resolve).with("PAXG").returns(paxg)
    KrakenAccount::SecurityResolver.expects(:resolve).with("BTC").returns(@security)

    KrakenAccount::Processor.new(@kraken_account).process

    paxg_buy = @account.entries.find_by!(external_id: "kraken_trade_paxg_tx", source: "kraken")
    assert_equal paxg, paxg_buy.trade.security
    assert_equal "Buy 0.998 PAXG", paxg_buy.name
    assert_equal "USDC", paxg_buy.currency
    assert_equal 0.998.to_d, paxg_buy.trade.qty

    btc_buy = @account.entries.find_by!(external_id: "kraken_trade_btc_tx", source: "kraken")
    assert_equal @security, btc_buy.trade.security
    assert_equal "Buy 0.001 BTC", btc_buy.name
    assert_equal "USD", btc_buy.currency
  end

  test "splits slash-form pairs with quotes outside the suffix list" do
    paxg = Security.create!(ticker: "CRYPTO:PAXG", name: "PAXG", exchange_operating_mic: "XKRA", offline: true)
    eth = Security.create!(ticker: "CRYPTO:ETH", name: "ETH", exchange_operating_mic: "XKRA", offline: true)
    @kraken_account.update!(
      raw_payload: {
        "asset_metadata" => {},
        "pair_metadata" => {}
      },
      raw_transactions_payload: {
        "trades" => {
          "jpy_tx" => trade_payload("buy", "1.0", "400000.00", "800.00", pair: "PAXG/JPY"),
          "xbt_tx" => trade_payload("buy", "1.0", "0.05", "0.0001", pair: "ETH/XBT")
        }
      }
    )
    KrakenAccount::SecurityResolver.expects(:resolve).with("PAXG").returns(paxg)
    KrakenAccount::SecurityResolver.expects(:resolve).with("ETH").returns(eth)

    KrakenAccount::Processor.new(@kraken_account).process

    jpy_buy = @account.entries.find_by!(external_id: "kraken_trade_jpy_tx", source: "kraken")
    assert_equal "Buy 1.0 PAXG", jpy_buy.name
    assert_equal "JPY", jpy_buy.currency

    xbt_buy = @account.entries.find_by!(external_id: "kraken_trade_xbt_tx", source: "kraken")
    assert_equal "Buy 1.0 ETH", xbt_buy.name
    assert_equal "BTC", xbt_buy.currency
  end

  test "skips a trade with a blank pair even when pair metadata has no wsname" do
    @kraken_account.update!(
      raw_transactions_payload: {
        "trades" => {
          "blank_tx" => trade_payload("buy", "0.001", "50.00", "0.10", pair: "")
        }
      }
    )

    assert_no_difference -> { @account.entries.where(source: "kraken").count } do
      KrakenAccount::Processor.new(@kraken_account).process
    end
  end

  test "skips ledger reconciliation for a legacy slash-pair trade whose currency and security do not match" do
    legacy_security = Security.create!(ticker: "CRYPTO:PAXG/JPY", name: "PAXG/JPY", exchange_operating_mic: "XKRA", offline: true)
    legacy_entry = @account.entries.create!(
      date: Date.current,
      name: "Buy 1.0 PAXG/JPY",
      amount: 400_000.to_d,
      currency: "USD",
      external_id: "kraken_trade_legacy_jpy_tx",
      source: "kraken",
      entryable: Trade.new(
        security: legacy_security,
        qty: 1.0.to_d,
        price: 400_000.to_d,
        currency: "USD",
        fee: 800.to_d,
        investment_activity_label: "Buy"
      )
    )
    @kraken_account.update!(
      raw_payload: { "asset_metadata" => {}, "pair_metadata" => {} },
      raw_transactions_payload: {
        "trades" => {
          "legacy_jpy_tx" => trade_payload("buy", "1.0", "400000.00", "800.00", pair: "PAXG/JPY")
        },
        "ledgers" => {
          "l1" => ledger_row("legacy_jpy_tx", "PAXG", amount: "1.00000000", fee: "0.00200000"),
          "l2" => ledger_row("legacy_jpy_tx", "JPY", amount: "-400000.00", fee: "800.00")
        }
      }
    )

    assert_no_difference -> { @account.entries.where(source: "kraken").count } do
      assert_no_difference -> { DebugLogEntry.where(provider_key: "kraken").count } do
        2.times { KrakenAccount::Processor.new(@kraken_account).process }
      end
    end

    legacy_entry.reload
    assert_equal "USD", legacy_entry.currency
    assert_equal 400_000.to_d, legacy_entry.amount
    assert_equal "Buy 1.0 PAXG/JPY", legacy_entry.name
    assert_equal legacy_security, legacy_entry.trade.security
    assert_equal "USD", legacy_entry.trade.currency
    assert_equal 1.0.to_d, legacy_entry.trade.qty
  end

  test "skips ledger reconciliation when stored security does not match even if currency matches" do
    legacy_security = Security.create!(ticker: "CRYPTO:PAXG/", name: "PAXG/", exchange_operating_mic: "XKRA", offline: true)
    legacy_entry = @account.entries.create!(
      date: Date.current,
      name: "Buy 1.0 PAXG/",
      amount: 2600.to_d,
      currency: "USDC",
      external_id: "kraken_trade_legacy_usdc_tx",
      source: "kraken",
      entryable: Trade.new(
        security: legacy_security,
        qty: 1.0.to_d,
        price: 2600.to_d,
        currency: "USDC",
        fee: 5.20.to_d,
        investment_activity_label: "Buy"
      )
    )
    @kraken_account.update!(
      raw_payload: { "asset_metadata" => {}, "pair_metadata" => {} },
      raw_transactions_payload: {
        "trades" => {
          "legacy_usdc_tx" => trade_payload("buy", "1.0", "2600.00", "5.20", pair: "PAXG/USDC")
        },
        "ledgers" => {
          "l1" => ledger_row("legacy_usdc_tx", "PAXG", amount: "1.00000000", fee: "0.00200000"),
          "l2" => ledger_row("legacy_usdc_tx", "USDC", amount: "-2600.00", fee: "0.00")
        }
      }
    )

    assert_no_difference -> { @account.entries.where(source: "kraken").count } do
      2.times { KrakenAccount::Processor.new(@kraken_account).process }
    end

    legacy_entry.reload
    assert_equal "USDC", legacy_entry.currency
    assert_equal 2600.to_d, legacy_entry.amount
    assert_equal "Buy 1.0 PAXG/", legacy_entry.name
    assert_equal legacy_security, legacy_entry.trade.security
    assert_equal 1.0.to_d, legacy_entry.trade.qty
  end

  test "leaves a protected legacy slash-pair entry unchanged across replays" do
    legacy_security = Security.create!(ticker: "CRYPTO:PAXG/JPY", name: "PAXG/JPY", exchange_operating_mic: "XKRA", offline: true)
    legacy_entry = @account.entries.create!(
      date: Date.current,
      name: "User edited PAXG",
      amount: 400_000.to_d,
      currency: "USD",
      external_id: "kraken_trade_protected_jpy_tx",
      source: "kraken",
      user_modified: true,
      entryable: Trade.new(
        security: legacy_security,
        qty: 1.0.to_d,
        price: 400_000.to_d,
        currency: "USD",
        fee: 800.to_d,
        investment_activity_label: "Buy"
      )
    )
    @kraken_account.update!(
      raw_payload: { "asset_metadata" => {}, "pair_metadata" => {} },
      raw_transactions_payload: {
        "trades" => {
          "protected_jpy_tx" => trade_payload("buy", "1.0", "400000.00", "800.00", pair: "PAXG/JPY")
        },
        "ledgers" => {
          "l1" => ledger_row("protected_jpy_tx", "PAXG", amount: "1.00000000", fee: "0.00200000"),
          "l2" => ledger_row("protected_jpy_tx", "JPY", amount: "-400000.00", fee: "800.00")
        }
      }
    )

    assert_no_difference -> { @account.entries.where(source: "kraken").count } do
      2.times { KrakenAccount::Processor.new(@kraken_account).process }
    end

    legacy_entry.reload
    assert_equal "USD", legacy_entry.currency
    assert_equal 400_000.to_d, legacy_entry.amount
    assert_equal "User edited PAXG", legacy_entry.name
    assert_equal legacy_security, legacy_entry.trade.security
    assert_equal 1.0.to_d, legacy_entry.trade.qty
  end

  test "reconciles a matching slash-pair trade once ledger rows arrive and stays idempotent on replay" do
    paxg = Security.create!(ticker: "CRYPTO:PAXG", name: "PAXG", exchange_operating_mic: "XKRA", offline: true)
    @kraken_account.update!(
      raw_payload: { "asset_metadata" => {}, "pair_metadata" => {} },
      raw_transactions_payload: {
        "trades" => {
          "jpy_tx" => trade_payload("buy", "1.0", "400000.00", "800.00", pair: "PAXG/JPY")
        }
      }
    )
    KrakenAccount::SecurityResolver.expects(:resolve).with("PAXG").returns(paxg)

    KrakenAccount::Processor.new(@kraken_account).process
    buy = @account.entries.find_by!(external_id: "kraken_trade_jpy_tx", source: "kraken")
    assert_equal "JPY", buy.currency
    assert_equal 400_000.to_d, buy.amount
    assert_equal 1.0.to_d, buy.trade.qty

    set_ledgers(
      "l1" => ledger_row("jpy_tx", "PAXG", amount: "1.00000000", fee: "0.00200000"),
      "l2" => ledger_row("jpy_tx", "JPY", amount: "-400000.00", fee: "800.00")
    )

    assert_no_difference -> { @account.entries.where(source: "kraken").count } do
      KrakenAccount::Processor.new(@kraken_account).process
    end

    buy.reload
    assert_equal paxg, buy.trade.security
    assert_equal "JPY", buy.currency
    assert_equal "JPY", buy.trade.currency
    assert_equal 400_800.to_d, buy.amount
    assert_equal 0.998.to_d, buy.trade.qty
    assert_equal "Buy 0.998 PAXG", buy.name

    assert_no_changes -> { buy.reload.updated_at } do
      KrakenAccount::Processor.new(@kraken_account).process
    end
  end

  test "reconciles a trade whose security was remapped before ledger rows arrived" do
    paxg = Security.create!(ticker: "CRYPTO:PAXG", name: "PAXG", exchange_operating_mic: "XKRA", offline: true)
    remapped = Security.create!(ticker: "PAXGUSD", name: "PAX Gold", exchange_operating_mic: "XNAS", offline: true)
    @kraken_account.update!(
      raw_payload: {
        "asset_metadata" => {
          "PAXG" => { "altname" => "PAXG" },
          "USDC" => { "altname" => "USDC" }
        },
        "pair_metadata" => {
          "PAXGUSDC" => { "altname" => "PAXGUSDC", "wsname" => "PAXG/USDC", "base" => "PAXG", "quote" => "USDC" }
        }
      },
      raw_transactions_payload: {
        "trades" => {
          "remap_tx" => trade_payload("buy", "1.0", "2600.00", "5.20", pair: "PAXG/USDC")
        }
      }
    )
    KrakenAccount::SecurityResolver.expects(:resolve).with("PAXG").returns(paxg)

    KrakenAccount::Processor.new(@kraken_account).process
    buy = @account.entries.find_by!(external_id: "kraken_trade_remap_tx", source: "kraken")
    holding = @account.holdings.create!(
      security: paxg,
      qty: 1.0,
      amount: 2600.0,
      currency: "USDC",
      date: Date.current,
      price: 2600.0
    )
    holding.remap_security!(remapped)
    assert_equal remapped, buy.trade.reload.security

    set_ledgers(
      "l1" => ledger_row("remap_tx", "PAXG", amount: "1.00000000", fee: "0.00200000"),
      "l2" => ledger_row("remap_tx", "USDC", amount: "-2600.00", fee: "5.20")
    )

    assert_no_difference -> { @account.entries.where(source: "kraken").count } do
      KrakenAccount::Processor.new(@kraken_account).process
    end

    buy.reload
    assert_equal remapped, buy.trade.reload.security
    assert_equal "USDC", buy.currency
    assert_equal 0.998.to_d, buy.trade.qty
    assert_equal 2605.20.to_d, buy.amount

    assert_no_changes -> { buy.reload.updated_at } do
      KrakenAccount::Processor.new(@kraken_account).process
    end
  end

  private

    def set_ledgers(ledgers)
      @kraken_account.update!(
        raw_transactions_payload: @kraken_account.raw_transactions_payload.merge("ledgers" => ledgers)
      )
    end

    # A trade's ledger rows carry its txid in `refid`, one row per asset moved.
    def ledger_row(refid, asset, amount:, fee:)
      {
        "refid" => refid, "time" => Time.current.to_f, "type" => "trade",
        "subtype" => "", "aclass" => "currency", "asset" => asset,
        "amount" => amount, "fee" => fee, "balance" => "0.00000000"
      }
    end

    def trade_payload(type, volume, cost, fee, pair: "XBTUSD")
      price = volume.to_d.zero? ? 0.to_d : cost.to_d / volume.to_d

      {
        "ordertxid" => "order_#{type}",
        "pair" => pair,
        "time" => Time.current.to_f,
        "type" => type,
        "price" => price.to_s("F"),
        "cost" => cost,
        "fee" => fee,
        "vol" => volume
      }
    end
end
