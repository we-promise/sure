require "test_helper"
require "minitest/mock"

class Holding::LotBookTest < ActiveSupport::TestCase
  include EntriesTestHelper

  # The pre-lot tracker implementation, copied exactly and kept here as the
  # oracle: under the average method the lot book must give the same
  # figure at every step, to 18 places. The tracker restates the cost
  # at every sale, which drifts from the average beyond the 30th digit; the
  # book keeps the average a sale leaves unchanged.
  class ReferenceTracker
    def initialize
      reset
    end

    def apply(price, qty)
      return if qty.nil?

      qty = qty.to_d
      return if qty.zero?

      qty.positive? ? buy(price, qty) : sell(qty)
    end

    def buy(price, qty)
      qty = qty&.to_d
      return if qty.nil? || !qty.positive?

      @unknown = true if price.nil?
      @total_cost += price.to_d * qty unless price.nil?
      @total_qty += qty
    end

    def sell(qty)
      qty = qty&.to_d
      return if qty.nil? || qty.zero? || @total_qty.zero?

      relieved_qty = [ qty.abs, @total_qty ].min
      @total_cost -= (@total_cost / @total_qty) * relieved_qty
      @total_qty -= relieved_qty

      reset if @total_qty <= 0
    end

    def split(ratio)
      @total_qty = Security::Split.scale(@total_qty, ratio)
    end

    def average_cost
      return nil if @total_qty.zero? || @unknown

      @total_cost / @total_qty
    end

    private
      def reset
        @total_cost = BigDecimal("0")
        @total_qty = BigDecimal("0")
        @unknown = false
      end
  end

  # The oracle behind the calculators' calls: the lot arguments are ignored and
  # a transfer-in is a no-op, which is what the calculators did before lots.
  class ReferenceCalculatorTracker < ReferenceTracker
    def apply(price, qty, **)
      super(price, qty)
    end

    def add_unknown(*, **); end

    # A user's figure covering every unit held: the pool restarts at it.
    def restate(unit_cost, held_qty:, **)
      reset
      @total_qty = held_qty.to_d
      @total_cost = unit_cost.to_d * @total_qty
    end

    def lots
      []
    end

    def settle_opening(*, **); end

    def unpriced?
      @unknown
    end
  end

  THIRD = BigDecimal("10") / 3

  SEQUENCES = {
    "buys, partial sells, full liquidation and a repurchase" => [
      [ :buy, 100, 10 ], [ :buy, 200, 10 ], [ :sell, 5 ], [ :buy, 150, 3 ], [ :sell, 18 ], [ :buy, 50, 2 ]
    ],
    "the two-parcel example" => [
      [ :buy, 12, 60 ], [ :buy, 20, 40 ], [ :sell, 40 ]
    ],
    "non-terminating relief and splits" => [
      [ :buy, 10, 10 ], [ :buy, BigDecimal("13.37"), 20 ], [ :sell, THIRD ], [ :split, Rational(3, 1) ],
      [ :sell, THIRD ], [ :buy, BigDecimal("7.77"), 1 ], [ :split, Rational(1, 7) ], [ :sell, BigDecimal("0.123") ]
    ],
    "an unknown price and a transfer lot" => [
      [ :buy, 10, 5 ], [ :unknown, 4 ], [ :buy, nil, 2 ], [ :sell, 3 ], [ :buy, 9, 3 ],
      [ :unknown, 2 ], [ :sell, 1 ]
    ]
  }.freeze

  SEQUENCES.each do |name, steps|
    test "lot book under average reproduces the tracker: #{name}" do
      book = Holding::LotBook.new
      reference = ReferenceTracker.new

      steps.each_with_index do |(op, *args), index|
        case op
        when :buy
          book.apply(args[0]&.to_d, args[1], source_id: index, acquired_on: Date.new(2024, 1, 1) + index)
          reference.apply(args[0]&.to_d, args[1])
        when :sell
          book.apply(nil, -args[0])
          reference.apply(nil, -args[0])
        when :split
          book.split(args[0])
          reference.split(args[0])
        when :unknown
          # A transfer-in never reached the tracker.
          book.add_unknown(args[0], source_id: index, acquired_on: Date.new(2024, 1, 1) + index)
        end

        if reference.average_cost.nil?
          assert_nil book.average_cost, "step #{index} (#{op})"
        else
          assert_in_delta reference.average_cost, book.average_cost,
                          BigDecimal("1e-18"), "step #{index} (#{op})"
        end
      end
    end
  end

  test "each acquisition is one lot, keyed by its source entry, and a later buy leaves earlier lots alone" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("12"), 60, source_id: "buy-1", acquired_on: Date.new(2024, 1, 10))
    first = book.lots.first

    book.apply(BigDecimal("20"), 40, source_id: "buy-2", acquired_on: Date.new(2024, 3, 5))

    assert_equal %w[buy-1 buy-2], book.lots.map(&:source_id)
    assert_equal [ Date.new(2024, 1, 10), Date.new(2024, 3, 5) ], book.lots.map(&:acquired_on)
    assert_equal first, book.lots.first, "the earlier lot is untouched by the later buy"
    assert_equal [ 12, 20 ], book.lots.map(&:unit_cost)
  end

  test "a sale under average relieves every lot pro rata and keeps each lot's own cost" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("12"), 60, source_id: "a")
    book.apply(BigDecimal("20"), 40, source_id: "b")

    book.apply(nil, -40)

    assert_equal [ 36, 24 ], book.lots.map(&:qty)
    assert_equal [ 12, 20 ], book.lots.map(&:unit_cost)
    assert_equal BigDecimal("15.2"), book.average_cost
    assert_equal book.average_cost, lots_weighted_mean(book)
  end

  test "a split restates every lot: more units at a lower cost, same money" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("12"), 60, source_id: "a")
    book.apply(BigDecimal("20"), 40, source_id: "b")

    book.split(Rational(2, 1))

    assert_equal [ 120, 80 ], book.lots.map(&:qty)
    assert_equal [ 6, 10 ], book.lots.map(&:unit_cost)
    assert_equal BigDecimal("7.6"), book.average_cost
  end

  test "a transfer-in is a lot of unknown cost and does not move the average" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("20"), 40, source_id: "buy")
    book.add_unknown(60, source_id: "transfer", acquired_on: Date.new(2024, 1, 10))

    assert_equal [ nil ], book.lots.select { |lot| lot.source_id == "transfer" }.map(&:unit_cost)
    assert_equal 100, book.open_qty
    assert_equal 20, book.average_cost, "the calculators, not the pool, report the position as unknown"
  end

  test "the lots' weighted mean matches the average to within rounding of a non-terminating relief" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("10"), 10, source_id: "a")
    book.apply(BigDecimal("13.37"), 20, source_id: "b")
    book.apply(nil, -THIRD)
    book.split(Rational(3, 1))
    book.apply(nil, -THIRD)

    assert_in_delta book.average_cost, lots_weighted_mean(book), BigDecimal("1e-12")
  end

  test "sum of open lot qty equals the running position after every step" do
    steps = [
      [ :buy, 10, 10 ], [ :buy, 12, 5 ], [ :unknown, 4 ], [ :sell, 7 ], [ :split, Rational(2, 1) ],
      [ :sell, THIRD ], [ :sell_from, 1, 1 ], [ :split, Rational(1, 3) ], [ :sell, 3 ], [ :buy, 9, 2 ]
    ]

    %w[average fifo].each do |method|
      book = Holding::LotBook.new(method: method)
      position = BigDecimal("0")

      steps.each_with_index do |(op, *args), index|
        case op
        when :buy
          book.apply(args[0].to_d, args[1], source_id: index)
          position += args[1]
        when :unknown
          book.add_unknown(args[0], source_id: index)
          position += args[0]
        when :sell
          book.apply(nil, -args[0], source_id: "sale-#{index}")
          position -= args[0]
        when :sell_from
          book.apply(nil, -args[1], source_id: "sale-#{index}", lot_source_id: args[0])
          position -= args[1]
        when :split
          book.split(args[0])
          position = Security::Split.scale(position, args[0])
        end

        label = "#{method}, step #{index} (#{op})"
        assert_equal position, book.open_qty, label
        assert_equal position, book.lots.sum(BigDecimal("0"), &:qty), label
      end
    end
  end

  test "selling out closes every lot, a transfer lot included" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("10"), 10, source_id: "a")
    book.add_unknown(5, source_id: "t")

    book.apply(nil, -15)

    assert_empty book.lots
    assert_equal 0, book.open_qty
  end

  # The pool never held the transferred units, so this sale empties it and it
  # resets. The position still holds 5 units, and the lots must still say so.
  test "a sale that empties the priced pool leaves every lot's share of what is still held" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("10"), 10, source_id: "buy")
    book.add_unknown(5, source_id: "transfer")

    book.apply(nil, -10)

    assert_nil book.average_cost
    assert_equal 5, book.open_qty
    assert_equal %w[buy transfer], book.lots.map(&:source_id)
  end

  test "a user's figure sets the cost of every open lot, a transfer lot included" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("100"), 1, source_id: "buy")
    book.add_unknown(1, source_id: "transfer")

    book.restate(BigDecimal("150"), held_qty: 2)

    assert_equal [ [ "buy", 1, 150 ], [ "transfer", 1, 150 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty, lot.unit_cost ] }
    assert_equal 150, book.average_cost
  end

  # The figure covers the units it was set for. The units beyond them are the
  # latest entered, which keep their own cost beside it.
  test "units beyond a user's figure keep the cost of the latest entered lots" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("100"), 1, source_id: "entered-later")
    book.apply(BigDecimal("200"), 1, source_id: "entered-first")
    entered = { "entered-first" => 0, "entered-later" => 1 }

    book.restate(BigDecimal("150"), held_qty: 2, covered_qty: 1) { |lot| entered[lot.source_id] }

    assert_equal [ [ "entered-later", 1, 100 ], [ "entered-first", 1, 150 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty, lot.unit_cost ] }
    assert_equal 125, book.average_cost, "(150 x 1 + 100 x 1) / 2"
  end

  test "a lot of unknown cost beyond a user's figure leaves the average unknown" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("200"), 1, source_id: "buy")
    book.add_unknown(1, source_id: "transfer")
    entered = { "buy" => 0, "transfer" => 1 }

    book.restate(BigDecimal("150"), held_qty: 2, covered_qty: 1) { |lot| entered[lot.source_id] }

    assert_nil book.average_cost
  end

  # Lots of equal rank, such as lots with no source entry or the two pieces
  # of a lot split by an earlier figure, are taken latest in the book first.
  test "units beyond a user's figure come from the latest of equally ranked lots" do
    ranks = [ 1, 2, 1, 2, 2, 0, 1, 2, 2, 2, 1, 0, 0, 0, 1, 0, 2 ]
    book = Holding::LotBook.new
    ranks.each_index { |index| book.apply(BigDecimal(index + 1), 1, source_id: index) }

    book.restate(BigDecimal("100"), held_qty: ranks.size, covered_qty: ranks.size - 1) { |lot| ranks[lot.source_id] }

    assert_equal [ 100 ] * 16 + [ 17 ], book.lots.map(&:unit_cost), "the last rank-2 lot in the book keeps its cost"
  end

  # A linked account can hold units from before its first imported trade,
  # which no lot represents; the figure covers them too.
  test "a user's figure covers units held beyond the lots" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("200"), 1, source_id: "buy")

    book.restate(BigDecimal("150"), held_qty: 3)
    book.apply(BigDecimal("190"), 1, source_id: "later")

    assert_equal 160, book.average_cost, "(150 x 3 + 190 x 1) / 4"
  end

  # The name Holding::CostBasisTracker is gone with this PR: the alias existed
  # only for the parity suite's oracle, which now lives on the copied class.
  test "the lot book keeps the tracker's public interface" do
    tracker = Holding::LotBook.new
    tracker.apply(BigDecimal("100"), BigDecimal("10"))
    tracker.buy(BigDecimal("200"), BigDecimal("10"))
    tracker.sell(BigDecimal("-5"))
    tracker.split(Rational(2, 1))

    assert_equal BigDecimal("75"), tracker.average_cost
  end

  # Random sequences, seeded so a failure replays: buys with and without a
  # price, transfers in, sales up to and beyond what is held (a shortfall the
  # next acquisitions fill), non-terminating reliefs and splits that do not
  # divide evenly.
  test "a book without lots gives the same figures as one with lots at every step" do
    random = Random.new(20261211)
    ratios = [ Rational(2, 1), Rational(1, 3), Rational(3, 2), Rational(1, 7), Rational(10, 1) ]

    200.times do |sequence|
      with_lots = Holding::LotBook.new
      without_lots = Holding::LotBook.new(track_lots: false)

      40.times do |step|
        label = "sequence #{sequence}, step #{step}"
        case random.rand(10)
        when 0..3
          price = random.rand(20).zero? ? nil : BigDecimal(random.rand(1..1_000_000)) / 100
          qty = BigDecimal(random.rand(1..1_000_000)) / 10_000
          [ with_lots, without_lots ].each { |book| book.apply(price, qty, source_id: step) }
        when 4
          qty = BigDecimal(random.rand(1..100_000)) / 1_000
          [ with_lots, without_lots ].each { |book| book.add_unknown(qty, source_id: step) }
        when 5..8
          held = with_lots.open_qty
          qty = if random.rand(4).zero? || held.zero?
            THIRD * random.rand(1..5)
          else
            (held * random.rand(1..120) / 100).round(8).nonzero? || held
          end
          [ with_lots, without_lots ].each { |book| book.apply(nil, -qty) }
        when 9
          ratio = ratios[random.rand(ratios.size)]
          [ with_lots, without_lots ].each { |book| book.split(ratio) }
        end

        assert_equal with_lots.open_qty, without_lots.open_qty, label
        assert_equal with_lots.shortfall, without_lots.shortfall, label
        assert_equal with_lots.unpriced?, without_lots.unpriced?, label
        if with_lots.average_cost.nil?
          assert_nil without_lots.average_cost, label
        else
          assert_equal with_lots.average_cost, without_lots.average_cost, label
        end
      end
    end
  end

  # The relief as it was before lots took it only when read: every open lot
  # restated, rounded and settled at every sale.
  class EagerLotBook < Holding::LotBook
    private
      def relieve_lots(qty)
        open = open_qty
        @shortfall += qty - open if qty > open
        return if open.zero?

        remaining = open - [ qty, open ].min
        @open_qty = remaining
        rescale_lots(remaining) { |lot| lot.with(qty: (lot.qty * remaining / open).round(Security::Split::QTY_SCALE)) }
      end
  end

  # Random sequences, seeded so a failure replays, with the lots read at
  # random steps, through a user's figure and an opening settled. The figures
  # match exactly at every step and the lots add up to exactly the open
  # quantity. A lot differs from the eager book's only by the rounding the
  # eager book kept at every relief, so by far less than a stored unit per
  # relief; a lot open in one book only holds no more than that.
  test "lots that take their reliefs when read match lots restated at every relief" do
    random = Random.new(20261212)
    ratios = [ Rational(2, 1), Rational(1, 3), Rational(3, 2), Rational(1, 7) ]
    tolerance = BigDecimal("1e-15")

    200.times do |sequence|
      deferred = Holding::LotBook.new
      eager = EagerLotBook.new
      books = [ deferred, eager ]

      40.times do |step|
        label = "sequence #{sequence}, step #{step}"
        case random.rand(14)
        when 0..3
          price = random.rand(20).zero? ? nil : BigDecimal(random.rand(1..1_000_000)) / 100
          qty = BigDecimal(random.rand(1..1_000_000)) / 10_000
          books.each { |book| book.apply(price, qty, source_id: step, acquired_on: step) }
        when 4
          qty = BigDecimal(random.rand(1..100_000)) / 1_000
          books.each { |book| book.add_unknown(qty, source_id: step) }
        when 5..9
          held = eager.open_qty
          qty = if random.rand(4).zero? || held.zero?
            THIRD * random.rand(1..5)
          else
            (held * random.rand(1..120) / 100).round(8).nonzero? || held
          end
          books.each { |book| book.apply(nil, -qty) }
        when 10
          ratio = ratios[random.rand(ratios.size)]
          books.each { |book| book.split(ratio) }
        when 11
          deferred.lots
        when 12
          cost = BigDecimal(random.rand(1..100_000)) / 100
          books.each { |book| book.restate(cost, held_qty: book.open_qty) }
        when 13
          books.each { |book| book.settle_opening(book.open_qty + BigDecimal("1e-15"), bound: Holding::LotBook::OPENING_RESIDUAL_BOUND) }
        end

        assert_equal eager.open_qty, deferred.open_qty, label
        assert_equal eager.shortfall, deferred.shortfall, label
        assert_equal eager.unpriced?, deferred.unpriced?, label
        if eager.average_cost.nil?
          assert_nil deferred.average_cost, label
        else
          assert_equal eager.average_cost, deferred.average_cost, label
        end
      end

      label = "sequence #{sequence}"
      assert_equal deferred.open_qty, deferred.lots.sum(BigDecimal("0"), &:qty), label
      assert_equal eager.unknown_cost?, deferred.unknown_cost?, label
      lots = deferred.lots.index_by(&:source_id)
      eager_lots = eager.lots.index_by(&:source_id)
      (lots.keys | eager_lots.keys).each do |source_id|
        lot, eager_lot = lots[source_id], eager_lots[source_id]
        assert_operator ((lot&.qty || 0) - (eager_lot&.qty || 0)).abs, :<=, tolerance, "#{label}, lot #{source_id}"
        assert eager_lot.unit_cost == lot.unit_cost, "#{label}, lot #{source_id}" if lot && eager_lot
      end
      assert_equal eager.ledger.map(&:source_id).sort_by(&:to_s), deferred.ledger.map(&:source_id).sort_by(&:to_s), label
    end
  end

  # One relief over lots that divide evenly: the same lots as before.
  test "a relief read at once gives each lot its exact share" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("10"), 3, source_id: "a")
    book.apply(BigDecimal("20"), 1, source_id: "b")
    book.apply(nil, -2)
    book.apply(BigDecimal("30"), 2, source_id: "c")
    book.apply(nil, -2)

    assert_equal [ BigDecimal("0.75"), BigDecimal("0.25"), BigDecimal("1") ], book.lots.map(&:qty)
    assert_equal 2, book.open_qty
  end

  test "a book without lots refuses to answer from lots" do
    book = Holding::LotBook.new(track_lots: false)
    book.apply(BigDecimal("10"), 10, source_id: "buy")
    book.add_unknown(5, source_id: "transfer")

    assert_raises(ArgumentError) { book.lots }
    assert_raises(ArgumentError) { book.ledger }
    assert_raises(ArgumentError) { book.unknown_cost? }
    assert_raises(ArgumentError) { book.restate(BigDecimal("12"), held_qty: 15) }
    assert_raises(ArgumentError) { book.settle_opening(15, bound: Holding::LotBook::OPENING_RESIDUAL_BOUND) }
    assert_equal 15, book.open_qty
    assert_equal 10, book.average_cost
  end

  test "a sale leaves the average as it stood and the cost's precision bounded" do
    book = Holding::LotBook.new(track_lots: false)
    book.apply(BigDecimal("10"), 3)
    book.apply(BigDecimal("11"), 4)
    average = book.average_cost

    book.apply(nil, -1)
    book.apply(nil, BigDecimal("-0.7"))
    assert_equal average, book.average_cost

    # Restating the cost at every sale lengthened it by about a dozen digits a
    # sale, so a few thousand trades carried tens of thousands of digits.
    2_000.times do |step|
      book.apply(BigDecimal(10 + step % 7), 3)
      book.apply(nil, -(book.open_qty / 7).round(8))
    end
    assert_operator book.average_cost.precision, :<, 100
  end

  test "a position of a few units of 10^-18 keeps its cost across a sale" do
    [ Holding::LotBook.new, Holding::LotBook.new(track_lots: false) ].each do |book|
      book.apply(BigDecimal("0.1"), BigDecimal("2e-18"))
      book.apply(nil, BigDecimal("-1e-18"))
      book.apply(BigDecimal("0.1"), BigDecimal("1e-18"))
      assert_equal BigDecimal("0.1"), book.average_cost

      book.apply(nil, BigDecimal("-1e-18"))
      book.split(Rational(2, 1))
      assert_equal BigDecimal("0.05"), book.average_cost
    end
  end

  test "only an average book can be built without lots" do
    assert_raises(ArgumentError) { Holding::LotBook.new(method: "fifo", track_lots: false) }
  end

  # --- Through the calculators and the materializer -------------------------

  test "materialize writes identical holdings with lots on the forward strategy" do
    travel_to Time.zone.local(2024, 6, 10, 12) do
      build_forward_fixture

      reference = dump_after(:forward, reference: true) { seed_locked_row }
      actual = dump_after(:forward, reference: false) { seed_locked_row }

      assert_equal reference, actual
      assert_fixture_not_vacuous(actual)
    end
  end

  test "materialize writes identical holdings with lots on the reverse strategy" do
    travel_to Time.zone.local(2024, 6, 10, 12) do
      build_reverse_fixture

      reference = dump_after(:reverse, reference: true) { seed_provider_rows }
      actual = dump_after(:reverse, reference: false) { seed_provider_rows }

      assert_equal reference, actual
      assert_fixture_not_vacuous(actual)
      assert(actual.any? { |row| row[4] == "provider" }, "a provider-only position is in the dump")
    end
  end

  test "locked manual row keeps its value through re-materialization with lots present" do
    travel_to Time.zone.local(2024, 6, 10, 12) do
      build_forward_fixture
      seed_locked_row
      locked = @account.holdings.find_by!(security: @parcels, date: d(5))

      Holding::Materializer.new(@account, strategy: :forward).materialize_holdings

      locked.reload
      assert_equal 99, locked.cost_basis
      assert_equal "manual", locked.cost_basis_source
      assert locked.cost_basis_locked
      assert_equal BigDecimal("15.2"), @account.holdings.find_by!(security: @parcels, date: d(4)).cost_basis,
        "the neighbouring unlocked row still takes the calculated figure"
    end
  end

  test "transfer-in leaves the position unknown while its lot is held, and known once sold out" do
    travel_to Time.zone.local(2024, 6, 10, 12) do
      build_forward_fixture

      calculator = Holding::ForwardCalculator.new(@account)
      calculator.calculate
      transfer_entry = @account.entries.find_by!(name: "Transfer in")

      Holding::Materializer.new(@account, strategy: :forward).materialize_holdings

      assert_nil cost_basis_on(@transferred, d(3)), "the transfer lot is held"
      assert_nil cost_basis_on(@transferred, d(4))
      assert_equal 15, cost_basis_on(@transferred, d(7)), "sold out on d5, then bought back at 15"
      rebuy = @account.entries.find_by!(date: d(7), entryable_type: "Trade", entryable_id: Trade.where(security: @transferred).select(:id))
      lots = calculator.instance_variable_get(:@lot_books)[@transferred.id].lots
      assert_equal [ [ rebuy.id, d(7), 8, 15 ] ], lots.map { |lot| [ lot.source_id, lot.acquired_on, lot.qty, lot.unit_cost ] },
        "the transfer lot and the first buy closed with the sell-out; only the rebuy is open"
      assert_not_includes lots.map(&:source_id), transfer_entry.id
    end
  end

  test "the reverse calculator books a lot per acquisition, a transfer-in included" do
    travel_to Time.zone.local(2024, 6, 10, 12) do
      build_reverse_fixture
      seed_provider_rows
      transfer, buy = @account.entries.where(entryable_id: Trade.where(security: @gapped).select(:id)).order(:date).to_a

      calculator = Holding::ReverseCalculator.new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account))
      calculator.calculate

      lots = calculator.instance_variable_get(:@lot_books)[@gapped.id].lots
      assert_equal [ [ transfer.id, d(2), 5, nil ], [ buy.id, d(4), 5, 150 ] ],
        lots.map { |lot| [ lot.source_id, lot.acquired_on, lot.qty, lot.unit_cost ] }
    end
  end

  # A short position has no open lots; the shortfall it leaves is filled before
  # a later acquisition opens one.
  test "sum of open lot qty equals the trade-driven position on every date" do
    travel_to Time.zone.local(2024, 6, 10, 12) do
      build_forward_fixture
      probe = PartitionProbe.new(@account, security_ids: [ @parcels.id, @transferred.id, @split.id, @negative.id ])

      probe.calculate

      assert_equal (d(1)..d(10)).count * 4, probe.checks.size, "every date for each of the four positions"
      probe.checks.each do |date, security_id, position, open_qty|
        assert_equal [ position.to_d, 0 ].max, open_qty, "#{Security.find(security_id).ticker} on #{date}"
      end
      assert(probe.checks.any? { |date, id, position, _| id == @negative.id && date == d(3) && position.zero? },
        "the transfer brings the short position back to zero")
      # Every movement kind is crossed: buy, sell, transfer, split.
      assert(probe.checks.any? { |_, id, position, _| id == @split.id && position == 81 }, "after the 3-for-1 split and the sales")
      assert(probe.checks.any? { |_, id, position, _| id == @transferred.id && position == 15 }, "the transfer lot is counted")
    end
  end

  test "selling exactly to zero stays known — the reopen after a clean close is not unknown" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("10"), 5, source_id: "a", acquired_on: Date.new(2024, 1, 1))

    book.apply(nil, -5)
    book.apply(BigDecimal("20"), 1, source_id: "b", acquired_on: Date.new(2024, 2, 1))

    assert_equal BigDecimal("20"), book.average_cost
  end

  test "relief that rounds a lot away keeps the open sum exact" do
    tiny = BigDecimal("1e-18")
    book = Holding::LotBook.new
    [ 3, 3, 3, 3, 3, 3, 2 ].each_with_index do |units, index|
      book.apply(10, units * tiny, source_id: "buy-#{index}", acquired_on: Date.new(2024, 1, 1))
    end

    book.apply(10, -16 * tiny)

    assert_equal 4 * tiny, book.open_qty
    assert(book.lots.all? { |lot| lot.qty.positive? })
  end

  test "relief that rounds every lot down gives the rest to the last lot" do
    book = Holding::LotBook.new
    3.times { |index| book.apply(10, 1, source_id: "buy-#{index}", acquired_on: Date.new(2024, 1, 1)) }

    book.apply(10, -2)

    assert_equal 1, book.open_qty
    assert_equal [ BigDecimal("0.333333333333333333"), BigDecimal("0.333333333333333333"), BigDecimal("0.333333333333333334") ],
                 book.lots.map(&:qty)
  end

  test "repeated partial relief keeps lot quantities at the trade scale and the open sum exact" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("1"), 1, source_id: "a", acquired_on: Date.new(2024, 1, 1))
    book.apply(BigDecimal("1"), 2, source_id: "b", acquired_on: Date.new(2024, 1, 2))

    # Five halves of the open position: the first relief divides by three, so
    # every lot quantity is a non-terminating decimal from there on.
    5.times { book.apply(nil, -BigDecimal("0.5")) }

    assert_equal BigDecimal("0.5"), book.open_qty, "the last-lot drift correction keeps the open sum exact"
    book.lots.each do |lot|
      decimals = lot.qty.to_s("F").split(".").last.to_s.length
      assert_operator decimals, :<=, Security::Split::QTY_SCALE,
        "lot #{lot.source_id} has #{decimals} decimal places after five partial sells"
    end
  end

  test "an uncovered sale leaves a shortfall that the next acquisition fills before any lot opens" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("10"), 5, source_id: "a", acquired_on: Date.new(2024, 1, 1))

    book.apply(nil, -100)
    assert_empty book.lots, "the ledger closes what it can"

    book.apply(BigDecimal("12"), 3, source_id: "tiny", acquired_on: Date.new(2024, 2, 1))
    assert_empty book.lots, "3 of the 95 missing units are absorbed, not opened"

    book.apply(BigDecimal("12"), 100, source_id: "fill", acquired_on: Date.new(2024, 3, 1))
    assert_equal [ BigDecimal("8") ], book.lots.map(&:qty), "only the remainder opens a lot: 100 minus the 92 still missing"
    assert_equal BigDecimal("8"), book.open_qty
    assert_equal %w[fill], book.lots.map(&:source_id)
    assert_equal BigDecimal("12"), book.average_cost, "the filled units carry the filling trade's cost"
  end

  class PartitionProbe < Holding::ForwardCalculator
    def checks
      @checks ||= []
    end

    private
      def build_holdings(portfolio, date, price_source: nil)
        portfolio.each do |security_id, qty|
          next unless @security_ids.include?(security_id)

          checks << [ date, security_id, qty, @lot_books[security_id].open_qty ]
        end
        super
      end
  end

  private
    def d(day)
      Date.new(2024, 6, day)
    end

    def lots_weighted_mean(book)
      book.lots.sum { |lot| lot.qty * lot.unit_cost } / book.open_qty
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

    def trade(security, qty, price, day, label: nil, fee: 0)
      entry = create_trade(security, account: @account, qty: qty, price: price, date: d(day), fee: fee)
      entry.entryable.update!(investment_activity_label: label) if label
      entry
    end

    # Four positions on one forward account: the two-parcel example, a
    # transfer-in that is sold out and bought back, a negative position a
    # transfer brings back to zero, and a 3-for-1 split with non-terminating
    # sales and a fee.
    def build_forward_fixture
      setup_account
      @parcels = priced_security("LOTA", 30)
      @transferred = priced_security("LOTB", 30)
      @negative = priced_security("LOTC", 30)
      @split = priced_security("LOTD", 30)

      trade(@parcels, 60, 12, 2)
      trade(@parcels, 40, 20, 4)
      trade(@parcels, -40, 25, 6)

      trade(@transferred, 5, 30, 2, label: Trade::TRANSFER_LABEL).update!(name: "Transfer in")
      trade(@transferred, 10, 10, 3)
      trade(@transferred, -15, 30, 5)
      trade(@transferred, 8, 15, 7)

      trade(@negative, -5, 30, 2)
      trade(@negative, 5, 30, 3, label: Trade::TRANSFER_LABEL)
      trade(@negative, 10, 10, 4)
      trade(@negative, -10, 30, 6)
      trade(@negative, 10, 20, 8)

      trade(@split, 10, 10, 2)
      trade(@split, 20, BigDecimal("13.37"), 3)
      Security::Split.create!(security: @split, ex_date: d(4), numerator: 3, denominator: 1, source: "manual")
      trade(@split, -6, 30, 5)
      trade(@split, -3, 30, 6)
      trade(@split, 1, BigDecimal("7.77"), 7, fee: BigDecimal("1.5"))
    end

    def seed_locked_row
      @account.holdings.create!(
        security: @parcels, date: d(5), qty: 100, price: 30, amount: 3000, currency: "USD",
        cost_basis: 99, cost_basis_source: "manual", cost_basis_locked: true
      )
    end

    # A linked account: a provider-only position with no trades, a position
    # with units held before its first imported trade, and a gapped import
    # whose trades net to more than the provider reports.
    def build_reverse_fixture
      setup_account
      @provider_only = priced_security("LOTE", 30)
      @opening = priced_security("LOTF", 30)
      @gapped = priced_security("LOTG", 30)

      trade(@opening, 10, 100, 3)
      trade(@opening, -4, 30, 5)
      trade(@opening, 2, 110, 7)

      trade(@gapped, 5, 30, 2, label: Trade::TRANSFER_LABEL)
      trade(@gapped, 5, 150, 4)

      coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
      @account_provider = AccountProvider.create!(account: @account, provider: coinstats_account)
    end

    def seed_provider_rows
      { @provider_only => [ 10, 50 ], @opening => [ 10, nil ], @gapped => [ 3, nil ] }.each do |security, (qty, basis)|
        @account.holdings.create!(
          security: security, date: d(10), qty: qty, price: 30, amount: qty * 30, currency: "USD",
          cost_basis: basis, cost_basis_source: basis && "provider", account_provider: @account_provider
        )
      end
    end

    # Materializes from an empty holdings table, so a figure left by an earlier
    # run cannot stand in for one this run failed to write.
    def dump_after(strategy, reference:)
      @account.holdings.delete_all
      yield

      run = -> { Holding::Materializer.new(@account.reload, strategy: strategy).materialize_holdings }
      if reference
        Holding::LotBook.stub(:new, ->(**) { ReferenceCalculatorTracker.new }) { run.call }
      else
        run.call
      end

      @account.holdings.order(:security_id, :date, :currency)
        .pluck(:date, :security_id, :qty, :cost_basis, :cost_basis_source, :cost_basis_locked, :currency)
    end

    def assert_fixture_not_vacuous(rows)
      assert_operator rows.size, :>, 20
      assert(rows.any? { |row| row[3].nil? }, "some rows are unknown")
      assert(rows.any? { |row| row[3].present? && row[4] == "calculated" }, "some rows are calculated")
    end

    def cost_basis_on(security, date)
      @account.holdings.find_by!(security: security, date: date).cost_basis
    end
end
