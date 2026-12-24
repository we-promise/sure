require "test_helper"

class Crypto::TransferFormTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @exchange = accounts(:crypto)
    @wallet = @exchange.family.accounts.create!(
      name: "Ledger", balance: 0, currency: "USD", owner: @exchange.owner, accountable: Crypto.new(subtype: "wallet")
    )
    @eth = Security.create!(ticker: "ETHUSD", name: "Ethereum", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    create_trade(@eth, account: @exchange, qty: 2, price: 2000, date: 10.days.ago.to_date)
  end

  test "moves units out of one account and into the other without moving cash" do
    assert_difference -> { @exchange.trades.count } => 1, -> { @wallet.trades.count } => 1 do
      assert transfer(sent_qty: "1", received_qty: "0.998").save
    end

    sent = @exchange.entries.trades.order(:created_at).last
    received = @wallet.entries.trades.sole

    assert_equal [ -1, BigDecimal("0.998") ], [ sent.trade.qty, received.trade.qty ]
    assert_equal [ "Sent 1 ETH", "Received 0.998 ETH" ], [ sent.name, received.name ]

    [ sent, received ].each do |entry|
      assert_equal @eth, entry.trade.security
      assert_equal 0, entry.amount
      assert_equal 2000, entry.trade.price
      assert entry.trade.internal_movement?
      assert entry.user_modified?
    end
  end

  test "everything arrives when no received quantity is given" do
    assert transfer(sent_qty: "0.000000000000000001").save

    assert_equal BigDecimal("0.000000000000000001"), @wallet.trades.sole.qty
  end

  test "moves the holdings and leaves cash and the cost of what stays alone" do
    Security::Price.create!(security: @eth, date: Date.current, price: 3000, currency: "USD")
    assert transfer(sent_qty: "0.5").save

    [ @exchange, @wallet ].each { |account| Holding::Materializer.new(account, strategy: :forward).materialize_holdings }

    left = @exchange.holdings.find_by!(security: @eth, date: Date.current)
    arrived = @wallet.holdings.find_by!(security: @eth, date: Date.current)

    assert_equal [ BigDecimal("1.5"), 2000 ], [ left.qty, left.cost_basis ]
    assert_equal [ BigDecimal("0.5"), 1500, nil ], [ arrived.qty, arrived.amount, arrived.cost_basis ]
  end

  test "an asset without market prices keeps its value in the receiving account" do
    assert transfer(sent_qty: "0.5").save
    Holding::Materializer.new(@wallet, strategy: :forward).materialize_holdings

    assert_equal [ 0, 2000 ], [ @wallet.entries.trades.sole.amount, @wallet.trades.sole.price ]
    arrived = @wallet.holdings.find_by!(security: @eth, date: Date.current)
    assert_equal [ 1000, nil ], [ arrived.amount, arrived.cost_basis ]
  end

  test "the price carried over follows a split since the last trade" do
    Security::Split.create!(security: @eth, ex_date: Date.tomorrow, numerator: 1, denominator: 10, source: "manual")

    assert transfer(sent_qty: "0.2", date: Date.tomorrow).save
    assert_equal 20_000, @wallet.trades.sole.price
  end

  test "market prices that start after the transfer do not replace the price carried over" do
    Security::Price.create!(security: @eth, date: Date.current, price: 3000, currency: "USD")

    assert transfer(date: 1.day.ago.to_date).save
    assert_equal 2000, @wallet.trades.sole.price
  end

  test "an account whose deletion was requested meanwhile sends nothing" do
    form = transfer
    Account.find(@exchange.id).update_columns(status: "pending_deletion")

    assert_no_difference "Entry.count" do
      assert_raises(ActiveRecord::RecordNotFound) { form.save }
    end
  end

  test "an account whose deletion was requested meanwhile receives nothing" do
    form = transfer
    assert_equal @wallet, form.to_account
    Account.find(@wallet.id).update_columns(status: "pending_deletion")

    assert_no_difference("Entry.count") { assert_not_saved form, :to_account }
  end

  test "an asset with market prices is left to them" do
    Security::Price.create!(security: @eth, date: Date.current, price: 3000, currency: "USD")

    assert transfer.save
    assert_equal 0, @wallet.trades.sole.price
  end

  test "a past transfer cannot take units that have left since" do
    create_trade(@eth, account: @exchange, qty: -1.5, price: 2000, date: 2.days.ago.to_date)

    late = transfer(sent_qty: "1", date: 4.days.ago.to_date)
    assert_not_saved late, :sent_qty
    assert_includes late.errors[:sent_qty].sole, I18n.l(2.days.ago.to_date, format: :long)
    assert transfer(sent_qty: "0.5", date: 4.days.ago.to_date).save
  end

  test "a past transfer from before a split is measured in the units of its date" do
    Security::Split.create!(security: @eth, ex_date: 3.days.ago.to_date, numerator: 1, denominator: 10, source: "manual")
    create_trade(@eth, account: @exchange, qty: -0.1, price: 20_000, date: 2.days.ago.to_date)

    assert_not_saved transfer(sent_qty: "1.1", date: 4.days.ago.to_date), :sent_qty
    assert transfer(sent_qty: "1", date: 4.days.ago.to_date).save
  end

  test "what is left after a past transfer is rounded by a later split as the holdings are" do
    Security::Split.create!(security: @eth, ex_date: 3.days.ago.to_date, numerator: 1, denominator: 3, source: "manual")
    sale = create_trade(@eth, account: @exchange, qty: BigDecimal("-0.333333333333333334"), price: 6000, date: 2.days.ago.to_date)

    assert_not_saved transfer(sent_qty: "1", date: 4.days.ago.to_date), :sent_qty
    sale.trade.update!(qty: BigDecimal("-0.333333333333333333"))
    assert transfer(sent_qty: "1", date: 4.days.ago.to_date).save
  end

  test "counts the units held after a split" do
    Security::Split.create!(security: @eth, ex_date: 5.days.ago.to_date, numerator: 1, denominator: 10, source: "manual")

    assert_equal({ @eth => BigDecimal("0.2") }, transfer.assets)
    assert_not_saved transfer(sent_qty: "0.3"), :sent_qty
    assert_not_saved transfer(sent_qty: "2.1", date: 6.days.ago.to_date), :sent_qty
    assert transfer(sent_qty: "0.2").save
  end

  test "syncs both accounts" do
    synced = []
    Entry.any_instance.stubs(:sync_account_later).with { synced << true }

    assert transfer.save
    assert_equal 2, synced.size
  end

  test "cannot send more than was held on the date" do
    assert_not_saved transfer(sent_qty: "2.1"), :sent_qty
    assert_not_saved transfer(sent_qty: "1", date: 11.days.ago.to_date), :sent_qty
  end

  test "cannot receive more than was sent" do
    assert_not_saved transfer(sent_qty: "1", received_qty: "1.1"), :received_qty
  end

  test "quantities must be positive numbers" do
    assert_not_saved transfer(sent_qty: ""), :sent_qty
    assert_not_saved transfer(sent_qty: "-1"), :sent_qty
    assert_not_saved transfer(sent_qty: "1", received_qty: "0"), :received_qty
  end

  test "needs a date and an asset the account has traded" do
    assert_not_saved transfer(date: ""), :date
    assert_not_saved transfer(security_id: securities(:aapl).id), :security
  end

  test "goes only to another manual crypto account the user can write to" do
    assert_not_saved transfer(to_account_id: @exchange.id), :to_account
    assert_not_saved transfer(to_account_id: accounts(:investment).id), :to_account
    assert_not_saved transfer(to_accounts: Account.none), :to_account

    AccountProvider.create!(account: @wallet, provider: plaid_accounts(:one))
    assert_not_saved transfer, :to_account
  end

  test "offers the assets still held" do
    create_trade(securities(:aapl), account: @exchange, qty: 1, price: 10, date: 5.days.ago.to_date)
    create_trade(securities(:aapl), account: @exchange, qty: -1, price: 10, date: 3.days.ago.to_date)

    assert_equal({ @eth => 2 }, transfer.assets)
    assert_not_saved transfer(security_id: securities(:aapl).id, date: 4.days.ago.to_date), :sent_qty
  end

  test "a sync that cannot be queued does not undo or fail a saved transfer" do
    Account.any_instance.stubs(:sync_later).raises(StandardError, "queue unavailable")

    assert_difference "Trade.count", 2 do
      assert transfer.save
    end
  end

  private
    def transfer(**attributes)
      Crypto::TransferForm.new(
        from_account: @exchange, to_accounts: @exchange.family.accounts, to_account_id: @wallet.id,
        security_id: @eth.id, date: Date.current, sent_qty: "1", **attributes
      )
    end

    def assert_not_saved(form, attribute)
      assert_no_difference "Entry.count" do
        assert_not form.save
      end
      assert_includes form.errors.attribute_names, attribute
    end
end
