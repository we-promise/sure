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

    trade.update_columns(updated_at: 1.day.ago)
    dividend.update_columns(updated_at: 1.day.ago)

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ], trades: [ trade_row("ADSK", "265681", "2", listing_exchange: "NASDAQ") ])

    listed = Security.find_by!(ticker: "ADSK", exchange_operating_mic: "XNAS")
    assert_equal listed, trade.reload.trade.security
    assert_operator trade.updated_at, :>, 1.minute.ago
    assert_operator dividend.reload.updated_at, :>, 1.minute.ago
    assert_equal [ listed, listed.id, written_at ], [ snapshot.reload.security, snapshot.provider_security_id, snapshot.updated_at ]
    assert_equal listed, calculated.reload.security
    assert_equal listed, opening.reload.security
    assert_equal listed.id, dividend.reload.transaction.extra["security_id"]
    assert_equal @old_row.id, other_dividend.reload.transaction.extra["security_id"]
    assert_nil @old_row.reload.exchange_operating_mic
  end

  test "a holding written to the row while the move is checked stays on it" do
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    late = nil
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ], raw_activities_payload: { "trades" => [] })
    migrator = IbkrAccount::ListingMigrator.new(@ibkr_account)
    account = @account
    old_row = @old_row
    migrator.define_singleton_method(:movable_collisions) do |*args|
      super(*args).tap do
        late = account.holdings.create!(security: old_row, date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD")
      end
    end

    migrator.migrate

    assert_equal "XNAS", snapshot.reload.security.exchange_operating_mic
    assert_equal @old_row, late.reload.security
  end

  test "a holding written to the row while the move is checked does not replace one on the listing" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    kept = @account.holdings.create!(security: listed, date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD")
    kept.update_columns(updated_at: 1.day.ago)
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ], raw_activities_payload: { "trades" => [] })
    migrator = IbkrAccount::ListingMigrator.new(@ibkr_account)
    account = @account
    old_row = @old_row
    migrator.define_singleton_method(:movable_collisions) do |*args|
      account.holdings.create!(security: old_row, date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD")
      super(*args)
    end

    migrator.migrate

    assert Holding.exists?(kept.id)
  end

  test "a listing created by another sync during the move is never moved onto itself" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    snapshot = ibkr_holding_on(listed, Date.new(2026, 5, 7))
    calculated = @account.holdings.create!(security: listed, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD")
    Security.stubs(:find_by_ticker_and_exchange).returns(nil).then.returns(listed)

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert Holding.exists?(snapshot.id)
    assert Holding.exists?(calculated.id)
  end

  test "a trade written to the row while the move is checked stays on it" do
    ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    late = nil
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ], raw_activities_payload: { "trades" => [] })
    migrator = IbkrAccount::ListingMigrator.new(@ibkr_account)
    account = @account
    old_row = @old_row
    migrator.define_singleton_method(:movable_collisions) do |*args|
      late = account.entries.create!(date: Date.new(2026, 3, 3), amount: 300, currency: "USD", name: "Buy",
                                     entryable: Trade.new(security: old_row, qty: 1, price: 300, currency: "USD"))
      super(*args)
    end

    migrator.migrate

    assert_equal @old_row, late.reload.trade.security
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
      "a trade in another currency" => -> {
        @account.entries.create!(date: Date.new(2026, 3, 3), amount: 300, currency: "EUR", name: "Buy",
                                 entryable: Trade.new(security: @old_row, qty: 1, price: 300, currency: "EUR"))
      },
      "a remapped holding" => -> { @account.holdings.where(security: @old_row).update_all(security_locked: true) }
    }

    cases.each do |name, blocker|
      Holding.where(account: @account).delete_all
      DebugLogEntry.delete_all
      snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
      blocker.call

      migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

      assert_equal @old_row, snapshot.reload.security, name
      assert DebugLogEntry.exists?(source: "IbkrAccount::ListingMigrator", level: "warn"), name
      Entry.where(account: @account).destroy_all
    end
  end

  test "a trade the user imported on the row moves with the contract" do
    csv = @account.entries.create!(date: Date.new(2026, 3, 3), amount: 300, currency: "USD", name: "Buy",
                                   entryable: Trade.new(security: @old_row, qty: 1, price: 300, currency: "USD"))
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    listed = Security.find_by!(ticker: "ADSK", exchange_operating_mic: "XNAS")
    assert_equal [ listed, listed ], [ csv.reload.trade.security, snapshot.reload.security ]
    assert_equal [ listed ], Security.where(ticker: "ADSK").where.not(id: @old_row.id).to_a
  end

  test "a row with only trades and no holding of the contract stays" do
    trade = ibkr_trade_on(@old_row, "1")

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal @old_row, trade.reload.trade.security
    assert_not DebugLogEntry.exists?(source: "IbkrAccount::ListingMigrator")
  end

  test "history stays when its move would meet another contract's or a corrected holding" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    other_contract = ibkr_holding_on(listed, Date.new(2026, 5, 7), conid: "999")

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])
    assert_equal [ @old_row, listed ], [ snapshot.reload.security, other_contract.reload.security ]

    other_contract.delete
    corrected = @account.holdings.create!(security: listed, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD",
                                          cost_basis: 250, cost_basis_source: "manual", cost_basis_locked: true)
    corrected.update_columns(updated_at: 1.day.ago)

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])
    assert_equal @old_row, snapshot.reload.security
    assert Holding.exists?(corrected.id)

    corrected.delete
    snapshot.update_columns(cost_basis: 250, cost_basis_source: "manual", cost_basis_locked: true)
    newer = @account.holdings.create!(security: listed, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD")

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])
    assert_equal @old_row, snapshot.reload.security
    assert Holding.exists?(newer.id)
  end

  test "a provider's snapshot outranks a calculated holding written later" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    snapshot.update_columns(updated_at: 2.days.ago)
    calculated = @account.holdings.create!(security: listed, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD")

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal listed, snapshot.reload.security
    assert_not Holding.exists?(calculated.id)
  end

  test "a snapshot kept through an unlink still outranks a calculated holding" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    ibkr_holding_on(@old_row, Date.new(2026, 5, 8))
    unlinked = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    unlinked.update_columns(account_provider_id: nil, updated_at: 2.days.ago)
    calculated = @account.holdings.create!(security: listed, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD")

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal listed, unlinked.reload.security
    assert_not Holding.exists?(calculated.id)
  end

  test "another contract's unlinked snapshot on the listing keeps the history where it is" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    other = ibkr_holding_on(listed, Date.new(2026, 5, 7), conid: "999")
    other.update_columns(account_provider_id: nil)

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal [ @old_row, listed ], [ snapshot.reload.security, other.reload.security ]
  end

  test "history moves to the row the import resolves the listing to" do
    sap = Security.create!(ticker: "SAP", name: "SAP")
    xetr = Security.create!(ticker: "SAP", name: "SAP", exchange_operating_mic: "XETR")
    # A legacy alias row stored before the alias was mapped.
    Security.create!(ticker: "SAP", name: "SAP", exchange_operating_mic: "XSWX").update_columns(exchange_operating_mic: "GER", created_at: 1.year.ago)
    snapshot = ibkr_holding_on(sap, Date.new(2026, 5, 7), conid: "14204", currency: "EUR")

    migrate(positions: [ position("SAP", "14204", "IBIS", currency: "EUR") ])

    assert_equal xetr, snapshot.reload.security
  end

  test "a holding the user remapped away from the row keeps its history there" do
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    target = Security.create!(ticker: "TGT", name: "Target")
    remapped = ibkr_holding_on(target, Date.new(2026, 5, 6))
    remapped.update_columns(provider_security_id: @old_row.id, security_locked: true)

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal @old_row, snapshot.reload.security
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
    assert DebugLogEntry.exists?(source: "IbkrAccount::ListingMigrator", level: "error")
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

  test "a refused row keeps the snapshot the report repeats" do
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 8))
    @account.entries.create!(date: Date.new(2026, 3, 3), amount: 300, currency: "EUR", name: "Buy",
                             entryable: Trade.new(security: @old_row, qty: 1, price: 300, currency: "EUR"))
    reported = position("ADSK", "265681", "NASDAQ").merge("security_id" => "US0527691069", "security_id_type" => "ISIN")
    @ibkr_account.update!(raw_holdings_payload: [ reported ], raw_activities_payload: {})

    IbkrAccount::Processor.new(@ibkr_account).process

    assert_equal [ @old_row, 10 ], [ snapshot.reload.security, snapshot.qty.to_i ]
  end

  test "a snapshot kept through a disconnect stays when the reconnected report repeats it" do
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 8))
    snapshot.update_columns(account_provider_id: nil)
    reported = position("ADSK", "265681", "NASDAQ").merge("security_id" => "US0527691069", "security_id_type" => "ISIN")
    @ibkr_account.update!(raw_holdings_payload: [ reported ], raw_activities_payload: {})
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    IbkrAccount::HoldingsProcessor.new(@ibkr_account).process

    assert_equal [ @old_row, 10 ], [ snapshot.reload.security, snapshot.qty.to_i ]
  end

  test "a dividend the report repeats keeps the security it was imported on" do
    dividend = @account.entries.create!(
      date: Date.new(2026, 5, 8), amount: -2.5, currency: "USD", name: "Dividend", source: "ibkr", external_id: "ibkr_cash_4002",
      entryable: Transaction.new(extra: { "security_id" => @old_row.id, "ibkr" => { "conid" => "265681" } })
    )
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ],
                          raw_activities_payload: { "cash_transactions" => [ dividend_row("265681") ] })

    IbkrAccount::ActivitiesProcessor.new(@ibkr_account).process

    assert_equal @old_row.id, dividend.reload.transaction.extra["security_id"]
  end

  test "a snapshot of another contract kept through an unlink keeps the row in place" do
    held = ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    unlinked = ibkr_holding_on(@old_row, Date.new(2026, 5, 6), conid: "999")
    unlinked.update_columns(account_provider_id: nil)

    migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal [ @old_row, @old_row ], [ held.reload.security, unlinked.reload.security ]
  end

  test "a repeated snapshot is refreshed even when the listing cannot be resolved" do
    snapshot = ibkr_holding_on(@old_row, Date.new(2026, 5, 8))
    reported = position("ADSK", "265681", "NASDAQ").merge("security_id" => "US0527691069", "security_id_type" => "ISIN")
    @ibkr_account.update!(raw_holdings_payload: [ reported ], raw_activities_payload: {})
    IbkrAccount::HoldingsProcessor.any_instance.stubs(:resolve_position_security).returns(nil)

    IbkrAccount::HoldingsProcessor.new(@ibkr_account).process

    assert_equal [ @old_row, 10 ], [ snapshot.reload.security, snapshot.qty.to_i ]
  end

  test "a failed move is reported so the caller can retry it" do
    ibkr_holding_on(@old_row, Date.new(2026, 5, 7))
    HoldingLot.stubs(:move!).raises(StandardError, "boom")

    assert_equal [ "ADSK (USD)" ], migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])
    HoldingLot.unstub(:move!)
    assert_equal [], migrate(positions: [ position("ADSK", "265681", "NASDAQ") ])
  end

  private

    def migrate(positions: [], trades: [])
      @ibkr_account.update!(raw_holdings_payload: positions, raw_activities_payload: { "trades" => trades })
      IbkrAccount::ListingMigrator.new(@ibkr_account).migrate
    end
end
