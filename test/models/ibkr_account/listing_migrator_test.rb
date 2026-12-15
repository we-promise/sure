require "test_helper"

class IbkrAccount::ListingMigratorTest < ActiveSupport::TestCase
  include IbkrListingTestHelper

  setup do
    setup_ibkr_account
    @old_row = Security.create!(ticker: "ADSK", name: "ADSK")
  end

  test "moves the contract's history onto its listing" do
    trade = ibkr_trade_on(@old_row, "1")
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    written_at = snapshot.updated_at
    calculated = @account.holdings.create!(security: @old_row, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD")
    opening = HoldingLot.create!(account: @account, security: @old_row, origin_security: @old_row, qty: 2, unit_cost: 250, currency: "USD")
    dividend = @account.entries.create!(
      date: Date.new(2026, 4, 1), amount: -2, currency: "USD", name: "Dividend", source: "ibkr", external_id: "ibkr_cash_1",
      entryable: Transaction.new(extra: { "security_id" => @old_row.id, "ibkr" => { "conid" => "265681" } })
    )
    other_dividend = @account.entries.create!(
      date: Date.new(2026, 4, 1), amount: -1, currency: "USD", name: "Dividend", source: "ibkr", external_id: "ibkr_cash_2",
      entryable: Transaction.new(extra: { "security_id" => @old_row.id, "ibkr" => { "conid" => "999" } })
    )

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ], trades: [ trade_row("ADSK", "265681", "2", listing_exchange: "NASDAQ") ])

    listed = Security.find_by!(ticker: "ADSK", exchange_operating_mic: "XNAS")
    assert_equal listed, trade.reload.trade.security
    assert_equal [ listed, listed.id, written_at ], [ snapshot.reload.security, snapshot.provider_security_id, snapshot.updated_at ]
    assert_equal listed, calculated.reload.security
    assert_equal listed, opening.reload.security
    assert_equal listed.id, dividend.reload.transaction.extra["security_id"]
    assert_equal @old_row.id, other_dividend.reload.transaction.extra["security_id"]
    assert_nil @old_row.reload.exchange_operating_mic
  end

  test "a holding already on the listing for the same day keeps the one written last" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    newer = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    older = @account.holdings.create!(security: listed, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD")
    older.update_columns(updated_at: 1.day.ago)

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal listed, newer.reload.security
    assert_not Holding.exists?(older.id)
  end

  test "a report that names two listings, or a blank one, moves nothing" do
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ], trades: [ trade_row("ADSK", "265681", "2", listing_exchange: "IBIS") ])
    migrate(
      positions: [ position("ADSK", "265681", "NASDAQ") ],
      trades: [ trade_row("MSFT", "272093", "3", listing_exchange: "NASDAQ"), trade_row("ADSK", "265681", "2", listing_exchange: "") ]
    )
    migrate(positions: [ position("ADSK", "265681", "NASDAQ"), position("ADSK", "999", "NASDAQ") ])

    assert_equal @old_row, snapshot.reload.security
  end

  test "a section whose query leaves the field out does not hold the move back" do
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ], trades: [ trade_row("ADSK", "265681", "2") ])

    assert_equal "XNAS", snapshot.reload.security.exchange_operating_mic
  end

  test "a row holding anything but this contract's IBKR history keeps all of it" do
    cases = {
      "another contract" => -> { ibkr_holding_on(@old_row, Date.new(2026, 5, 6), conid: "999") },
      "another currency" => -> { ibkr_holding_on(@old_row, Date.new(2026, 5, 6), currency: "EUR") },
      "another provider" => -> { other_provider_holding_on(@old_row, Date.new(2026, 5, 6)) },
      "a manual trade" => -> {
        @account.entries.create!(date: Date.new(2026, 3, 3), amount: 300, currency: "USD", name: "Buy",
                                 entryable: Trade.new(security: @old_row, qty: 1, price: 300, currency: "USD"))
      },
      "a remapped holding" => -> { @account.holdings.where(security: @old_row).update_all(security_locked: true) }
    }

    cases.each do |name, blocker|
      Holding.where(account: @account).delete_all
      snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
      blocker.call

      migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

      assert_equal @old_row, snapshot.reload.security, name
      Entry.where(account: @account).destroy_all
    end
  end

  test "history stays when another provider holds the listing on one of its days" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    other_provider_holding_on(listed, Date.new(2026, 5, 7))

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal @old_row, snapshot.reload.security
  end

  test "a failure is logged and the rest of the report still migrates" do
    msft = Security.create!(ticker: "MSFT", name: "MSFT")
    adsk = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    msft_holding = ibkr_holding_on(msft, Date.new(2026, 5, 7), conid: "272093")
    HoldingLot.stubs(:move!).raises(StandardError, "boom").then.returns(nil)

    migrate(positions: [ position("ADSK", "265681", "NASDAQ"), position("MSFT", "272093", "NASDAQ") ])

    assert_equal [ @old_row, "XNAS" ], [ adsk.reload.security, msft_holding.reload.security.exchange_operating_mic ]
    assert DebugLogEntry.exists?(source: "IbkrAccount::ListingMigrator")
  end

  test "an account sync imports the report on the listing with its history" do
    trade = ibkr_trade_on(@old_row, "1")
    ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ], raw_activities_payload: {})

    IbkrAccount::Processor.new(@ibkr_account).process

    listed = Security.find_by!(ticker: "ADSK", exchange_operating_mic: "XNAS")
    assert_equal listed, trade.reload.trade.security
    assert_equal [ listed ], @account.holdings.where(account_provider_id: @ibkr_account.account_provider.id).map(&:security).uniq
  end

  private

    def migrate(positions: [], trades: [])
      @ibkr_account.update!(raw_holdings_payload: positions, raw_activities_payload: { "trades" => trades })
      IbkrAccount::ListingMigrator.new(@ibkr_account).migrate
    end
end
