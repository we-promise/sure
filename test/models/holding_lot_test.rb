require "test_helper"

class HoldingLotTest < ActiveSupport::TestCase
  include EntriesTestHelper

  TODAY = Time.zone.local(2024, 6, 10, 12)
  TWO_THIRDS_UP = BigDecimal("0.666666666666666667")
  TWO_THIRDS_LAST = BigDecimal("0.666666666666666666")

  # --- The book ---------------------------------------------------------------

  test "a sale with nothing held, then a transfer-in, keeps the book's lots equal to the position" do
    book = Holding::LotBook.new

    book.apply(nil, -5)
    book.add_unknown(5, source_id: "transfer")

    assert_equal 0, book.open_qty, "the transfer fills the 5 already sold"

    book.apply(BigDecimal("10"), 10, source_id: "buy")

    assert_equal 10, book.open_qty
    assert_equal [ [ "transfer", 0 ], [ "buy", 10 ] ], book.ledger.map { |lot| [ lot.source_id, lot.qty ] }
  end

  test "a split restates the shortfall with the position" do
    book = Holding::LotBook.new
    book.apply(nil, -6)
    book.split(Rational(2, 1))

    book.add_unknown(12, source_id: "transfer")

    assert_equal 0, book.open_qty, "12 post-split units were already sold"
  end

  test "a pro-rata rounding residual lands on the last open lot of the book" do
    book = Holding::LotBook.new
    %w[a b c].each { |id| book.apply(BigDecimal("10"), 1, source_id: id) }

    book.apply(nil, -1)

    assert_equal [ TWO_THIRDS_UP, TWO_THIRDS_UP, TWO_THIRDS_LAST ], book.lots.map(&:qty)
  end

  # --- Stored lots ------------------------------------------------------------

  test "a buy after lots exist adds one derived lot and leaves the earlier one alone" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTA", 30)
      trade(security, 60, 12, 2)
      materialize(:forward)
      first = HoldingLot.sole

      assert_difference "HoldingLot.count", 1 do
        trade(security, 40, 20, 4)
        materialize(:forward)
      end

      first_after = HoldingLot.find(first.id)
      assert_equal [ 60, 12, d(2) ], [ first_after.qty, first_after.unit_cost, first_after.acquired_on ]
      assert_equal first.created_at, first_after.created_at
      assert_equal [ 40, 20 ], HoldingLot.where.not(id: first.id).pick(:qty, :unit_cost)
    end
  end

  test "a sale with nothing held, then a transfer-in, keeps the stored lots equal to the position" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTC", 30)
      trade(security, -5, 30, 2)
      transfer = trade(security, 5, 30, 3, label: Trade::TRANSFER_LABEL)
      trade(security, 10, 10, 4)

      materialize(:forward)

      assert_equal 10, holding_qty(security, d(10))
      assert_equal 10, HoldingLot.where(security: security).sum(:qty)
      assert_equal 0, HoldingLot.find_by!(source_entry: transfer).qty
    end
  end

  test "a pro-rata rounding residual lands on the last open lot" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTR", 30)
      trade(security, 1, 10, 2)
      trade(security, 1, 10, 3)
      trade(security, 1, 10, 4)
      trade(security, -1, 30, 5)

      materialize(:forward)

      assert_equal [ TWO_THIRDS_UP, TWO_THIRDS_UP, TWO_THIRDS_LAST ],
        HoldingLot.where(security: security).order(:acquired_on).pluck(:qty)
    end
  end

  test "sum of open lot qty equals snapshot qty on every date" do
    setup_account
    @parcels = priced_security("LOTP", 30)
    @split = priced_security("LOTS", 30)
    @moved = priced_security("LOTT", 30)
    trade(@parcels, 60, 12, 2)
    trade(@parcels, 40, 20, 4)
    trade(@parcels, -40, 25, 6)
    trade(@split, 10, 10, 2)
    trade(@split, 20, BigDecimal("13.37"), 3)
    Security::Split.create!(security: @split, ex_date: d(4), numerator: 3, denominator: 1, source: "manual")
    trade(@split, -7, 30, 5)
    trade(@moved, 5, 30, 3, label: Trade::TRANSFER_LABEL)
    trade(@moved, 10, 10, 4)
    trade(@moved, -4, 30, 8)

    (2..10).each do |day|
      travel_to Time.zone.local(2024, 6, day, 12) do
        materialize(:forward)

        [ @parcels, @split, @moved ].each do |security|
          assert_equal holding_qty(security, d(day)), HoldingLot.where(security: security).sum(:qty),
            "#{security.ticker} on #{d(day)}"
        end
      end
    end
    assert_equal 83, holding_qty(@split, d(10)), "the split and a sale are crossed"
  end

  # Fixtures only ever leave 10^-18; a real gap is far wider and is not
  # rounding, so it stays for in_partition to catch.
  test "the opening lot does not absorb a residual above the bound" do
    book = Holding::LotBook.new
    book.add_unknown(BigDecimal("10"))
    book.apply(BigDecimal("10"), 2, source_id: "buy")

    book.settle_opening(BigDecimal("12.000001"), bound: Holding::LotBook::OPENING_RESIDUAL_BOUND)
    assert_equal [ BigDecimal("10"), BigDecimal("2") ], book.lots.map(&:qty), "above the bound"

    book.settle_opening(BigDecimal("12.000000000001"), bound: Holding::LotBook::OPENING_RESIDUAL_BOUND)
    assert_equal [ BigDecimal("10.000000000001"), BigDecimal("2") ], book.lots.map(&:qty), "at the bound"
  end

  # buy, sell and add_unknown all read their quantity through to_d.
  test "the residual target is read as a decimal, as the other book entries are" do
    book = Holding::LotBook.new
    book.add_unknown(BigDecimal("12"))

    book.settle_opening("12.000000000001", bound: Holding::LotBook::OPENING_RESIDUAL_BOUND)

    assert_equal [ BigDecimal("12.000000000001") ], book.lots.map(&:qty)
  end

  test "the residual never takes a lot to nothing" do
    book = Holding::LotBook.new
    book.add_unknown(BigDecimal("1e-13"))

    book.settle_opening(BigDecimal("0"), bound: Holding::LotBook::OPENING_RESIDUAL_BOUND)

    assert_equal [ BigDecimal("1e-13") ], book.lots.map(&:qty)
  end

  test "deleting a trade deletes its derived lot" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTD", 30)
      keep = trade(security, 10, 12, 2)
      gone = trade(security, 5, 20, 4)
      materialize(:forward)

      gone.destroy!

      assert_equal [ keep.id ], HoldingLot.pluck(:source_entry_id)
    end
  end

  test "a buy edited into a sale loses its lot on the next materialization" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTE", 30)
      keep = trade(security, 10, 12, 2)
      edited = trade(security, 5, 20, 4)
      materialize(:forward)

      edited.entryable.update!(qty: -5)
      materialize(:forward)

      assert_equal [ keep.id ], HoldingLot.pluck(:source_entry_id)
      assert_equal 5, HoldingLot.sole.qty
    end
  end

  # As SnaptradeAccount::SplitSecurityRepair and the security rake tasks do.
  test "a trade moved to another security without its lot takes the lot along at the next materialization" do
    travel_to TODAY do
      setup_account
      from = priced_security("LOTJ", 30)
      to = priced_security("LOTK", 30)
      entry = trade(from, 10, 12, 2)
      materialize(:forward)
      lot = HoldingLot.sole

      Trade.where(id: entry.entryable_id).update_all(security_id: to.id)
      materialize(:forward)

      assert_equal [ lot.id, to.id ], HoldingLot.sole.then { |moved| [ moved.id, moved.security_id ] }
    end
  end

  # --- Remap and reset --------------------------------------------------------

  test "remap moves lots with their trades" do
    travel_to TODAY do
      setup_account
      old_security = priced_security("LOTO", 30)
      new_security = priced_security("LOTN", 30)
      trade(old_security, 10, 40, 2)
      trade(new_security, 5, 100, 2)
      materialize(:forward)
      ids = HoldingLot.order(:id).pluck(:id)

      @account.holdings.find_by!(security: old_security, date: d(10)).remap_security!(new_security)

      assert_equal [ new_security.id ], HoldingLot.distinct.pluck(:security_id), "moved with the trades, before any sync"

      materialize(:forward, security_ids: [ new_security.id ])

      assert_equal ids, HoldingLot.order(:id).pluck(:id), "re-keyed, not merged or rebuilt"
      assert_equal 60, @account.holdings.find_by!(security: new_security, date: d(10)).cost_basis
    end
  end

  test "remap onto a position with its own opening lot merges the two" do
    setup_account
    old_security = priced_security("LOTQ", 30)
    new_security = priced_security("LOTW", 30)
    holding = @account.holdings.create!(security: old_security, date: d(10), qty: 4, price: 30, amount: 120, currency: "USD")
    moved = opening_lot(old_security, 4)
    kept = opening_lot(new_security, 6)

    holding.remap_security!(new_security)

    assert_equal [ kept.id ], HoldingLot.opening.where(security: new_security).pluck(:id), "the target keeps its row"
    assert_equal 10, kept.reload.qty, "4 moved onto the target's 6"
    assert_not HoldingLot.exists?(moved.id)
  end

  test "merged opening lot keeps its cost only when both sides agree" do
    [ [ 25, 25, 25 ], [ 25, 30, nil ], [ nil, 30, nil ], [ 25, nil, nil ] ].each do |moved_cost, kept_cost, merged_cost|
      setup_account
      old_security = priced_security("LOTM#{moved_cost}#{kept_cost}", 30)
      new_security = priced_security("LOTK#{moved_cost}#{kept_cost}", 30)
      holding = @account.holdings.create!(security: old_security, date: d(10), qty: 4, price: 30, amount: 120, currency: "USD")
      opening_lot(old_security, 4).update!(unit_cost: moved_cost)
      kept = opening_lot(new_security, 6)
      kept.update!(unit_cost: kept_cost)

      holding.remap_security!(new_security)

      message = "moved #{moved_cost.inspect} onto #{kept_cost.inspect}"
      if merged_cost.nil?
        assert_nil kept.reload.unit_cost, message
      else
        assert_equal merged_cost, kept.reload.unit_cost, message
      end
    end
  end

  test "merged opening lot drops its cost when the two costs are in different currencies" do
    setup_account
    old_security = priced_security("LOTMC", 30)
    new_security = priced_security("LOTKC", 30)
    holding = @account.holdings.create!(security: old_security, date: d(10), qty: 4, price: 30, amount: 120, currency: "USD")
    opening_lot(old_security, 4).update!(unit_cost: 25, currency: "EUR")
    kept = opening_lot(new_security, 6)
    kept.update!(unit_cost: 25)

    holding.remap_security!(new_security)

    assert_equal 10, kept.reload.qty
    assert_nil kept.unit_cost, "25 EUR and 25 USD are not one cost"
  end

  # A lot with no units has no cost to disagree with, and a clamp row is
  # exactly that.
  test "merging an opening lot with no units leaves the target's cost" do
    setup_account
    old_security = priced_security("LOTZ", 30)
    new_security = priced_security("LOTY", 30)
    holding = @account.holdings.create!(security: old_security, date: d(10), qty: 0, price: 30, amount: 0, currency: "USD")
    empty = opening_lot(old_security, 0)
    empty.update!(clamped: true)
    kept = opening_lot(new_security, 5)
    kept.update!(unit_cost: 50)

    holding.remap_security!(new_security)

    assert_equal [ 5, 50 ], [ kept.reload.qty, kept.unit_cost ]
    assert_not HoldingLot.exists?(empty.id)
  end

  # A clamp row holds no units, so the units moved onto it keep their cost,
  # and the merged lot is no longer a clamp.
  test "merging an opening lot onto a clamp row keeps the moved lot's cost" do
    setup_account
    old_security = priced_security("LOTZ", 30)
    new_security = priced_security("LOTY", 30)
    holding = @account.holdings.create!(security: old_security, date: d(10), qty: 10, price: 30, amount: 300, currency: "USD")
    opening_lot(old_security, 10).update!(unit_cost: 5)
    clamp = opening_lot(new_security, 0)
    clamp.update!(clamped: true)

    holding.remap_security!(new_security)

    assert_equal [ 10, 5, false ], [ clamp.reload.qty, clamp.unit_cost, clamp.clamped ]
  end

  # With nothing to merge into, the clamp row moves as any opening lot does.
  # Dropping it would lose the flag that keeps the position's basis unknown.
  test "an opening lot with no units and no target moves with its clamp" do
    setup_account
    old_security = priced_security("LOTZ", 30)
    new_security = priced_security("LOTY", 30)
    holding = @account.holdings.create!(security: old_security, date: d(10), qty: 0, price: 30, amount: 0, currency: "USD")
    empty = opening_lot(old_security, 0)
    empty.update!(clamped: true)

    holding.remap_security!(new_security)

    assert_equal [ new_security.id, true ], [ empty.reload.security_id, empty.clamped ]
  end

  # The drop is keyed on the units, not the clamp: an unclamped lot with no
  # units is dropped as well.
  test "an unclamped opening lot with no units is dropped, not merged" do
    setup_account
    old_security = priced_security("LOTZ", 30)
    new_security = priced_security("LOTY", 30)
    holding = @account.holdings.create!(security: old_security, date: d(10), qty: 0, price: 30, amount: 0, currency: "USD")
    empty = opening_lot(old_security, 0)
    kept = opening_lot(new_security, 5)
    kept.update!(unit_cost: 50)

    holding.remap_security!(new_security)

    assert_equal [ 5, 50 ], [ kept.reload.qty, kept.unit_cost ]
    assert_not HoldingLot.exists?(empty.id)
  end

  # --- User-set lot cost --------------------------------------------------------

  test "a user-set cost on a transfer-in lot resolves the position, forward" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTU", 30)
      transfer = trade(security, 60, 30, 2, label: Trade::TRANSFER_LABEL)
      trade(security, 40, 20, 3)
      materialize(:forward)
      assert_nil @account.holdings.find_by!(security: security, date: d(10)).cost_basis, "unknown before"

      HoldingLot.find_by!(source_entry: transfer).set_manual_total_cost!(720)
      materialize(:forward)

      assert_equal BigDecimal("15.2"), @account.holdings.find_by!(security: security, date: d(10)).cost_basis
      assert_equal 12, HoldingLot.find_by!(source_entry: transfer).unit_cost
    end
  end

  test "a user-set cost replaces a buy's price, and unlocking returns it to the trade" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTP", 30)
      trade(security, 60, 12, 2)
      buy = trade(security, 40, 20, 3)
      materialize(:forward)
      assert_equal BigDecimal("15.2"), @account.holdings.find_by!(security: security, date: d(10)).cost_basis

      lot = HoldingLot.find_by!(source_entry: buy)
      lot.set_manual_total_cost!(600)
      materialize(:forward)
      assert_equal BigDecimal("13.2"), @account.holdings.find_by!(security: security, date: d(10)).cost_basis, "(720 + 600) / 100"

      lot.reload.unlock_cost!
      materialize(:forward)
      assert_equal BigDecimal("15.2"), @account.holdings.find_by!(security: security, date: d(10)).cost_basis
      assert_nil lot.reload.manual_total_cost
    end
  end

  test "a user-set lot cost survives a split and a partial sale" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTS", 30)
      buy = trade(security, 10, 100, 2)
      Security::Split.create!(security: security, ex_date: d(4), numerator: 2, denominator: 1, source: "manual")
      trade(security, -5, 90, 6)
      materialize(:forward)
      lot = HoldingLot.find_by!(source_entry: buy)
      assert_equal [ 15, 50 ], [ lot.qty, lot.unit_cost ], "20 after the split, 5 sold"

      lot.set_manual_total_cost!(1500)
      materialize(:forward)

      assert_equal 75, lot.reload.unit_cost, "1500 over the 10 bought, halved by the split"
      assert_equal 75, @account.holdings.find_by!(security: security, date: d(10)).cost_basis
    end
  end

  test "a whole-position lock outranks a user-set lot cost" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTL", 30)
      buy = trade(security, 10, 20, 2)
      materialize(:forward)
      @account.holdings.find_by!(security: security, date: d(10)).set_manual_cost_basis!(99)

      HoldingLot.find_by!(source_entry: buy).set_manual_total_cost!(150)
      materialize(:forward)

      assert_equal 99, @account.holdings.find_by!(security: security, date: d(10)).cost_basis
    end
  end

  # --- Clamped positions ---------------------------------------------------------

  # --- The fallback reads user-set lot costs ------------------------------------

  test "a user-set lot cost of zero is the holding's cost, alone and in a batch" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTN", 60)
      buy = trade(security, 10, 50, 2)
      materialize(:forward)

      HoldingLot.find_by!(source_entry: buy).set_manual_total_cost!(0)
      materialize(:forward)

      holding = @account.holdings.find_by!(security: security, date: d(10))
      assert_equal [ 0, "calculated", false ], [ holding.cost_basis, holding.cost_basis_source, holding.cost_basis_locked ]
      assert_equal Money.new(0, "USD"), holding.avg_cost

      batched = Holding.find(holding.id)
      Holding.preload_avg_costs([ batched ])
      assert_equal Money.new(0, "USD"), batched.avg_cost
    end
  end

  # With no rate for the buy's currency, the trade's own price converts to
  # nothing, so clearing the user's figure leaves the cost unknown.
  test "clearing a lot cost whose buy has no rate leaves the basis unknown, forward" do
    travel_to TODAY do
      setup_account
      security = priced_security("LOTX", 60)
      buy = create_trade(security, account: @account, qty: 10, price: 45, currency: "EUR", date: d(2))
      lot_cost_set_then_cleared(security, buy, date: d(10)) { materialize(:forward) }
    end
  end

  test "a fifo sale of a position costing 10^9 or more a unit stores its disposal" do
    travel_to TODAY do
      @account = families(:empty).accounts.create!(name: "VND", balance: 0, cash_balance: 0, currency: "VND", cost_basis_method: "fifo", accountable: Investment.new)
      security = Security.create!(ticker: "BRKD", name: "BRKD")
      Security::Price.insert_all((d(1)..d(10)).map { |date| { security_id: security.id, date: date, price: 700_000, currency: "USD" } })
      ExchangeRate.insert_all((d(1)..d(10)).map { |date| { from_currency: "USD", to_currency: "VND", date: date, rate: 25_000 } })
      create_trade(security, account: @account, qty: 2, price: 700_000, currency: "USD", date: d(2))
      sale = create_trade(security, account: @account, qty: -1, price: 700_000, currency: "USD", date: d(3))

      materialize(:forward)

      assert_equal BigDecimal("17500000000"), HoldingLotDisposal.find_by!(sale_entry_id: sale.id).unit_cost
    end
  end

  private
    def d(day)
      Date.new(2024, 6, day)
    end

    def setup_account
      @family = families(:empty)
      @account = @family.accounts.create!(name: "Lots", balance: 20000, cash_balance: 20000, currency: "USD", accountable: Investment.new)
    end

    def priced_security(ticker, price)
      security = Security.create!(ticker: ticker, name: ticker)
      Security::Price.insert_all((d(1)..d(10)).map { |date| { security_id: security.id, date: date, price: price, currency: "USD" } })
      security
    end

    def trade(security, qty, price, day, label: nil)
      entry = create_trade(security, account: @account, qty: qty, price: price, date: d(day))
      entry.entryable.update!(investment_activity_label: label) if label
      entry
    end

    def provider_holding(security, qty, basis)
      @account.holdings.create!(
        security: security, date: d(10), qty: qty, price: 30, amount: qty * 30, currency: "USD",
        cost_basis: basis, cost_basis_source: basis && "provider", account_provider: @account_provider
      )
    end

    def opening_lot(security, qty)
      HoldingLot.create!(account: @account, security: security, origin_security: security, qty: qty, currency: "USD")
    end

    def lot_cost_set_then_cleared(security, buy, date:)
      yield
      lot = HoldingLot.find_by!(source_entry: buy)
      lot.set_manual_total_cost!(500)
      yield
      assert_equal 50, @account.holdings.find_by!(security: security, date: date).cost_basis

      lot.reload.unlock_cost!
      yield

      holding = @account.holdings.find_by!(security: security, date: date)
      assert_nil holding.cost_basis
      assert_nil holding.avg_cost
    end

    def materialize(strategy, security_ids: nil)
      Holding::Materializer.new(@account.reload, strategy: strategy, security_ids: security_ids).materialize_holdings
    end

    def holding_qty(security, date)
      @account.holdings.find_by!(security: security, date: date).qty
    end
end
