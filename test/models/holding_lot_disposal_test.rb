require "test_helper"

class HoldingLotDisposalTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include SqlQueryCapture

  TODAY = Time.zone.local(2024, 6, 10, 12)

  # --- The book ---------------------------------------------------------------

  test "under fifo the book consumes the oldest lot first and records what each sale took" do
    book = Holding::LotBook.new(method: "fifo")
    book.apply(BigDecimal("12"), 60, source_id: "first")
    book.apply(BigDecimal("20"), 40, source_id: "second")

    book.apply(BigDecimal("25"), -70, source_id: "sale")

    assert_equal [ [ "sale", "first", 60, 12 ], [ "sale", "second", 10, 20 ] ],
      book.disposals.map { |d| [ d.sale_id, d.lot_source_id, d.qty, d.unit_cost ] }
    assert_equal [ [ "second", 30 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty ] }
    assert_equal 20, book.average_cost
  end

  test "under fifo a sale beyond the open lots records the excess at an unknown cost" do
    book = Holding::LotBook.new(method: "fifo")
    book.apply(BigDecimal("12"), 5, source_id: "buy")

    book.apply(nil, -8, source_id: "sale")

    assert_equal [ [ "buy", 5, 12 ], [ nil, 3, nil ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }
    assert_equal 0, book.open_qty
  end

  test "under fifo a purchase covers a transfer out's shortfall before a later sale's" do
    book = Holding::LotBook.new(method: "fifo")
    book.apply(nil, -4)
    book.apply(nil, -6, source_id: "sale")

    book.apply(BigDecimal("20"), 5, source_id: "cover")

    assert_equal [ [ nil, 5, nil ], [ "cover", 1, 20 ] ],
      book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }
  end

  test "under fifo a split keeps an older shortfall ahead of a later sale's" do
    book = Holding::LotBook.new(method: "fifo")
    book.apply(nil, -10, source_id: "s1")
    book.split(Rational(2, 1))
    book.apply(nil, -10, source_id: "s2")

    book.apply(BigDecimal("100"), 20, source_id: "b1")
    book.apply(BigDecimal("200"), 10, source_id: "b2")

    # s1's 20 post-split shares are filled first, all by b1, and keep their
    # unknown cost because the cover is in other shares than s1 sold. Only then
    # does b2 price s2.
    assert_equal [ [ "s1", nil, 10, nil ], [ "s2", "b2", 10, 200 ] ],
      book.disposals.map { |d| [ d.sale_id, d.lot_source_id, d.qty, d.unit_cost ] }
    assert_empty book.lots
  end

  test "under fifo a split that does not divide evenly leaves no sliver of an older shortfall queued" do
    book = Holding::LotBook.new(method: "fifo")
    book.apply(nil, -2, source_id: "s1")
    book.apply(nil, -2, source_id: "s2")
    book.split(Rational(1, 3))
    # Covers the 4/3 short shares, leaving 26/3 as a lot.
    book.apply(BigDecimal("30"), 10, source_id: "cover")

    book.apply(nil, -20, source_id: "s3")
    book.apply(BigDecimal("10"), 20, source_id: "b2")

    s3 = book.disposals.select { |d| d.sale_id == "s3" }
    assert_equal %w[cover b2], s3.map(&:lot_source_id),
      "the later short sale is priced in full, with no unknown-cost sliver left by the split's rounding"
    assert_equal 20, s3.sum(&:qty)
  end

  test "under fifo a shortfall that a split scales to nothing fills nothing" do
    book = Holding::LotBook.new(method: "fifo")
    book.apply(nil, BigDecimal("-0.000000000000000001"), source_id: "s1")
    book.apply(nil, -2, source_id: "s2")
    book.split(Rational(1, 3))
    # The position is 2.000000000000000001 short, 0.666666666666666667 after
    # the split; s1's entry scales to nothing, so all of it is s2's.
    book.apply(BigDecimal("30"), BigDecimal("0.666666666666666667"), source_id: "cover")

    book.apply(nil, -1, source_id: "s3")
    book.apply(BigDecimal("10"), 1, source_id: "b2")

    assert_equal [ [ "b2", 1, 10 ] ],
      book.disposals.select { |d| d.sale_id == "s3" }.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }
    assert_equal 0, book.open_qty
  end

  test "under average the book records no disposals" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("12"), 60, source_id: "first")
    book.apply(BigDecimal("20"), 40, source_id: "second")

    book.apply(BigDecimal("25"), -40, source_id: "sale")

    assert_empty book.disposals
    assert_equal BigDecimal("15.2"), book.average_cost
  end

  test "under fifo a consumed transfer-in lot no longer makes the cost unknown" do
    fifo = Holding::LotBook.new(method: "fifo")
    fifo.add_unknown(10, source_id: "transfer")
    fifo.apply(BigDecimal("12"), 10, source_id: "buy")
    assert fifo.unknown_cost?

    fifo.apply(BigDecimal("30"), -10, source_id: "sale")

    assert_not fifo.unknown_cost?
    assert_equal 12, fifo.average_cost
  end

  test "a transfer-in sold under fifo leaves the remaining position's basis known, forward and reverse" do
    travel_to TODAY do
      %i[forward reverse].each do |strategy|
        figures = %w[average fifo].map do |method|
          setup_account(method: method)
          security = priced_security("FIFT#{strategy.to_s[0]}#{method[0]}", 30)
          trade(security, 10, 30, 2).entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
          trade(security, 10, 12, 3)
          trade(security, -10, 30, 5)
          if strategy == :reverse
            link_account
            @account.holdings.create!(security: security, date: d(10), qty: 10, price: 30, amount: 300, currency: "USD", account_provider: @account_provider)
          end
          materialize(strategy)
          @account.holdings.find_by!(security: security, date: d(9)).cost_basis
        end

        assert_equal [ nil, 12 ], figures, "#{strategy}: average stays unknown until the position closes"
      end
    end
  end

  # --- The Example from the lot cost basis proposal ---------------------------
  # 60 bought at $12, 40 at $20; 40 sold at $25.

  # --- A named lot ------------------------------------------------------------

  test "under fifo a sale naming a lot consumes it first, then the oldest" do
    book = Holding::LotBook.new(method: "fifo")
    book.apply(BigDecimal("12"), 60, source_id: "first")
    book.apply(BigDecimal("20"), 40, source_id: "second")

    book.apply(BigDecimal("25"), -70, source_id: "sale", lot_source_id: "second")

    assert_equal [ [ "second", 40, 20 ], [ "first", 30, 12 ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }
    assert_equal [ [ "first", 30 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty ] }
  end

  test "what is left of a named lot keeps its place, so the next sale still takes the oldest" do
    book = Holding::LotBook.new(method: "fifo")
    book.apply(BigDecimal("12"), 60, source_id: "first")
    book.apply(BigDecimal("20"), 40, source_id: "second")
    book.apply(BigDecimal("25"), -10, source_id: "named", lot_source_id: "second")

    book.apply(BigDecimal("25"), -10, source_id: "unnamed")

    assert_equal [ [ "named", "second" ], [ "unnamed", "first" ] ], book.disposals.map { |d| [ d.sale_id, d.lot_source_id ] }
    assert_equal [ [ "first", 50 ], [ "second", 30 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty ] }
  end

  # A user's figure that covers part of an acquisition leaves it as two open
  # lots of one source: here 5 at the user's $20 and 5 at the $10 paid.
  %w[fifo hifo lifo].each do |method|
    test "under #{method} a sale naming an acquisition held in two pieces takes both before another lot" do
      { "named bought first" => %w[named other], "named bought second" => %w[other named] }.each do |label, order|
        book = book_with_split_lot(method, order: order)

        book.apply(BigDecimal("25"), -10, source_id: "sale", lot_source_id: "named")

        assert_equal [ [ "named", 5, 10 ], [ "named", 5, 20 ] ],
          book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }.sort, label
        assert_equal [ [ "other", 5, 30 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty, lot.unit_cost ] }, label
      end
    end
  end

  test "a sale of part of a named acquisition takes its pieces in the method's order" do
    { "fifo" => 20, "hifo" => 20, "lifo" => 10 }.each do |method, first_cost|
      book = book_with_split_lot(method)
      book.apply(BigDecimal("25"), -3, source_id: "small", lot_source_id: "named")
      book.apply(BigDecimal("25"), -4, source_id: "across", lot_source_id: "named")

      assert_equal [ [ "small", 3, first_cost ], [ "across", 2, first_cost ], [ "across", 2, 30 - first_cost ] ],
        book.disposals.map { |d| [ d.sale_id, d.qty, d.unit_cost ] }, method
      assert_equal [ [ "named", 3 ], [ "other", 5 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty ] }, method
    end
  end

  test "a sale larger than every piece of a named acquisition goes on in the method's order" do
    { "fifo" => "other", "hifo" => "dearest", "lifo" => "newest" }.each do |method, next_lot|
      book = book_with_split_lot(method)
      book.apply(BigDecimal("40"), 5, source_id: "dearest")
      book.apply(BigDecimal("5"), 5, source_id: "newest")

      book.apply(BigDecimal("25"), -12, source_id: "sale", lot_source_id: "named")

      assert_equal [ [ "named", 5 ], [ "named", 5 ], [ next_lot, 2 ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty ] }, method
    end
  end

  test "a named lot in one piece is consumed first under every method" do
    { "fifo" => 20, "hifo" => 20, "lifo" => 10 }.each do |method, next_cost|
      book = book_with_split_lot(method)

      book.apply(BigDecimal("25"), -7, source_id: "sale", lot_source_id: "other")

      assert_equal [ [ "other", 5, 30 ], [ "named", 2, next_cost ] ],
        book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }, method
    end
  end

  # The opening lot has no source, so "no name" must not match it.
  test "under lifo a sale naming no lot leaves the opening lot for last" do
    book = Holding::LotBook.new(method: "lifo")
    book.add_unknown(5)
    book.apply(BigDecimal("12"), 5, source_id: "buy")

    book.apply(BigDecimal("25"), -5, source_id: "sale")

    assert_equal [ [ "buy", 5, 12 ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }
  end

  test "under average a named lot is ignored" do
    book = Holding::LotBook.new
    book.apply(BigDecimal("12"), 60, source_id: "first")
    book.apply(BigDecimal("20"), 40, source_id: "second")

    book.apply(BigDecimal("25"), -40, source_id: "sale", lot_source_id: "second")

    assert_equal [ [ "first", 36 ], [ "second", 24 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty ] }
    assert_equal BigDecimal("15.2"), book.average_cost
  end

  test "naming the $20 lot realizes $200 and leaves $12 avg, forward and reverse" do
    travel_to TODAY do
      %i[forward reverse].each do |strategy|
        setup_account(method: "fifo")
        @security = priced_security("NAM#{strategy.to_s[0]}", 30)
        trade(@security, 60, 12, 2)
        twenty = trade(@security, 40, 20, 4)
        sale = trade(@security, -40, 25, 6)
        if strategy == :reverse
          link_account
          @account.holdings.create!(security: @security, date: d(10), qty: 60, price: 30, amount: 1800, currency: "USD",
            account_provider: @account_provider)
        end
        materialize(strategy)
        assert_equal 520, gain(sale), "#{strategy}: oldest first without a name"

        name_lot(sale, twenty)
        materialize(strategy)

        assert_equal 200, gain(sale), strategy
        assert_equal 12, @account.holdings.find_by!(security: @security, date: d(9)).cost_basis, strategy
      end
    end
  end

  test "naming a lot larger than its open qty consumes the rest by the account method" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMR", 30)
      trade(security, 60, 12, 2)
      twenty = trade(security, 40, 20, 4)
      sale = trade(security, -70, 25, 6)
      name_lot(sale, twenty)
      materialize(:forward)

      assert_equal 1750 - 1160, gain(sale), "40 x $20 named, then 30 x $12 oldest = $1,160"
      assert_equal 12, @account.holdings.find_by!(security: security, date: d(10)).avg_cost.amount
    end
  end

  # 5 bought at $10 and their basis locked at $20, then the purchase edited to
  # 10: the figure covers 5 units and the other 5 keep the $10. The other lot,
  # 5 at $30, is entered afterwards, dated after the named purchase or before.
  %w[fifo hifo lifo].each do |method|
    test "under #{method} naming a purchase a locked cost covers in part sells all of it, whichever lot is older" do
      travel_to TODAY do
        [ 4, 2 ].each do |other_day|
          setup_account(method: method)
          @security = priced_security("NP#{method[0]}#{other_day}", 30)
          named = trade(@security, 5, 10, 3)
          materialize(:forward)
          @account.holdings.find_by!(security: @security, date: d(3)).set_manual_cost_basis!(20)
          travel 1.minute
          named.entryable.update!(qty: 10)
          other = trade(@security, 5, 30, other_day)
          sale = trade(@security, -10, 25, 6)
          name_lot(sale, named)

          materialize(:forward)

          label = "other lot bought on day #{other_day}"
          assert_equal [ [ named.id, 5, 10 ], [ named.id, 5, 20 ] ],
            HoldingLotDisposal.where(sale_entry: sale).order(:unit_cost).map { |d| [ d.lot_source_entry_id, d.qty, d.unit_cost ] }, label
          assert_equal 250 - 150, gain(sale), label
          assert_equal [ [ other.id, 5, 30 ] ],
            @account.holding_lots.where("qty > 0").map { |lot| [ lot.source_entry_id, lot.qty, lot.unit_cost ] }, label
        end
      end
    end
  end

  test "a named lot that is no longer open falls back to oldest first" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMC", 30)
      trade(security, 60, 12, 2)
      twenty = trade(security, 40, 20, 4)
      name_lot(trade(security, -40, 25, 5), twenty)
      later = trade(security, -20, 25, 6)
      name_lot(later, twenty)
      materialize(:forward)

      assert_equal 500 - 240, gain(later), "the $20 lot is gone, so 20 x $12"
    end
  end

  test "an average account ignores a named lot" do
    travel_to TODAY do
      setup_account
      sale = example_trades
      twenty = @account.entries.find_by!(date: d(4))
      Trade.find(sale.entryable_id).update_columns(lot_source_entry_id: twenty.id)

      assert_no_difference "HoldingLotDisposal.count" do
        materialize(:forward)
      end
      assert_equal [ 392, BigDecimal("15.2") ], [ gain(sale), avg_cost_on(d(10)) ]
    end
  end

  test "naming another account's lot is rejected" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMX", 30)
      sale = trade(security, -10, 25, 6)
      mine = @account
      setup_account(method: "fifo")
      theirs = trade(security, 40, 20, 4)
      sale_trade = Trade.find(sale.entryable_id)

      assert_not sale_trade.update(lot_source_entry: theirs)
      assert sale_trade.errors.of_kind?(:lot_source_entry, :invalid)
      assert_nil sale_trade.reload.lot_source_entry_id
      assert_equal mine, sale.account
    end
  end

  test "a sale can name only an earlier acquisition of its own security, in a fifo account" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMV", 30)
      other_security = priced_security("NAMW", 30)
      earlier = trade(security, 40, 20, 4)
      later = trade(security, 40, 20, 7)
      other = trade(other_security, 40, 20, 4)
      another_sale = trade(security, -1, 25, 5)
      same_day = trade(security, 5, 20, 6)
      sale_entry = trade(security, -10, 25, 6)
      entered_in_order(same_day, sale_entry)
      sale = Trade.find(sale_entry.entryable_id)

      [ later, other, another_sale ].each do |entry|
        assert_not sale.update(lot_source_entry: entry), entry.name
        sale.reload
      end
      assert sale.update(lot_source_entry: same_day), "an acquisition on the sale's own date"
      assert sale.update(lot_source_entry: earlier)
      assert_not Trade.find(earlier.entryable_id).update(lot_source_entry: earlier), "a buy names no lot"
      transfer_out = Trade.find(trade(security, -1, 25, 6).entryable_id)
      transfer_out.update!(investment_activity_label: Trade::TRANSFER_LABEL)
      assert_not transfer_out.update(lot_source_entry: earlier), "a transfer out names no lot"

      sale.update_columns(lot_source_entry_id: nil)
      @account.update!(cost_basis_method: "average")
      assert_not sale.reload.update(lot_source_entry: earlier), "an average account names no lot"
    end
  end

  # The book replays a day's trades in the order they were entered, so a buy
  # entered after the sale on its day is not yet a lot when the sale runs.
  test "a same-day buy is offered only when it was entered before the sale" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMS", 30)
      trade(security, 10, 20, 2)
      before, sale, after = [ [ 5, 22 ], [ -3, 25 ], [ 4, 24 ] ].map { |qty, price| trade(security, qty, price, 6) }
      entered_in_order(before, sale, after)

      choices = Trade.find(sale.entryable_id).lot_choices.to_a
      assert_includes choices, before
      assert_not_includes choices, after
      assert_not Trade.find(sale.entryable_id).update(lot_source_entry: after), "a buy the sale replays before"
    end
  end

  # Rows imported together share a created_at, so a sell-to-cover on the day of
  # its vest has nothing but the ids to order it; the vest is offered, and the
  # replay sells from it, whichever id is lower.
  test "a same-day buy stamped with the sale's created_at is offered and sold from" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMV", 30)
      trade(security, 10, 20, 2)
      sale = trade(security, -3, 25, 6)
      vest = trade(security, 5, 22, 6)
      Entry.where(id: [ sale.id, vest.id ]).update_all(created_at: TODAY)
      Entry.where(id: sale.id).update_all(id: "00000000-0000-0000-0000-000000000001")
      Entry.where(id: vest.id).update_all(id: "ffffffff-ffff-ffff-ffff-ffffffffffff")
      vest_id = "ffffffff-ffff-ffff-ffff-ffffffffffff"

      sale_trade = Trade.find(sale.entryable_id)
      assert_includes sale_trade.lot_choices.pluck(:id), vest_id
      sale_trade.update!(lot_source_entry_id: vest_id)

      materialize(:forward)

      assert_equal [ [ vest_id, 3 ] ], HoldingLotDisposal.where(sale_entry_id: "00000000-0000-0000-0000-000000000001").pluck(:lot_source_entry_id, :qty).map { |id, qty| [ id, qty.to_i ] }
    end
  end

  test "a sale's held choice stays offered even once the replay no longer reaches it first" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMU", 30)
      trade(security, 10, 20, 2)
      sale = trade(security, -3, 25, 6)
      after = trade(security, 4, 24, 6)
      entered_in_order(sale, after)
      Trade.where(id: sale.entryable_id).update_all(lot_source_entry_id: after.id)

      assert_includes Trade.find(sale.entryable_id).lot_choices.to_a, after
    end
  end

  test "a named same-day lot entered before the sale is the one it sells from" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMT", 30)
      trade(security, 10, 20, 2)
      same_day = trade(security, 5, 22, 6)
      sale = trade(security, -3, 25, 6)
      entered_in_order(same_day, sale)
      name_lot(sale, same_day)

      materialize(:forward)

      assert_equal [ [ same_day.id, 3 ] ], HoldingLotDisposal.where(sale_entry_id: sale.id).pluck(:lot_source_entry_id, :qty).map { |id, qty| [ id, qty.to_i ] }
    end
  end

  test "editing a sale keeps a choice it already holds, even one it could no longer make" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMK", 30)
      twenty = trade(security, 40, 20, 4)
      sale = trade(security, -10, 25, 6)
      name_lot(sale, twenty)
      @account.update!(cost_basis_method: "average")
      sale_trade = Trade.find(sale.entryable_id)
      assert_empty sale_trade.lot_choices, "an average account offers none"

      assert sale_trade.update(qty: -5, price: 26)
      assert_equal twenty.id, sale_trade.reload.lot_source_entry_id
    end
  end

  # A lot earlier sales emptied cannot be sold from, so it is not offered; a
  # lot the sale itself (or a later one) emptied was still open on its date.
  test "a sale is offered only the lots still open on its date" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMO", 30)
      first = trade(security, 10, 20, 2)
      first_sale = trade(security, -10, 25, 3)
      second = trade(security, 10, 22, 4)
      later_sale = trade(security, -5, 25, 6)
      materialize(:forward)

      assert_equal [ first ], Trade.find(first_sale.entryable_id).lot_choices.to_a, "the lot this sale emptied"
      assert_equal [ second ], Trade.find(later_sale.entryable_id).lot_choices.to_a, "the lot an earlier sale emptied was offered"
      assert_not Trade.find(later_sale.entryable_id).update(lot_source_entry: first), "a sold-out lot can be named by a crafted submit"
    end
  end

  # Two sales on one day replay in the order they were entered, so a lot the
  # first one emptied is gone before the second runs. Offering it would let
  # the second name a lot the replay can no longer find, and the book would
  # fall back to oldest-first without saying so.
  test "a lot an earlier sale on the same day emptied is not offered" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMS", 30)
      first = trade(security, 10, 20, 2)
      second = trade(security, 10, 22, 3)
      first_sale = trade(security, -10, 25, 5)
      later_sale = trade(security, -5, 25, 5)
      entered_in_order(first_sale, later_sale)
      materialize(:forward)

      assert_equal [ first, second ], Trade.find(first_sale.entryable_id).lot_choices.to_a, "both lots are open when the first sale runs"
      assert_equal [ second ], Trade.find(later_sale.entryable_id).lot_choices.to_a, "the lot the earlier sale that day emptied was offered"
      assert_not Trade.find(later_sale.entryable_id).update(lot_source_entry: first)
    end
  end

  # A transfer out consumes lots without recording a disposal, so a lot it
  # emptied after the sale looks the same as one emptied before it. The lot
  # was still open on the sale's date, so it stays offered and can be named.
  test "a lot a later transfer out emptied is still offered" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMT", 30)
      trade(security, 10, 20, 2)
      second = trade(security, 10, 22, 3)
      sale = trade(security, -5, 25, 4)
      transfer_out(security, -15, 6)
      materialize(:forward)

      assert_equal 0, HoldingLot.derived.find_by!(source_entry_id: second.id).qty, "the transfer out empties the lot"
      assert_includes Trade.find(sale.entryable_id).lot_choices.to_a, second
      assert Trade.find(sale.entryable_id).update(lot_source_entry: second), "a lot open on the sale's date can be named"
    end
  end

  test "lots a transfer out emptied before the sale are not offered" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMU", 30)
      first = trade(security, 10, 20, 2)
      second = trade(security, 10, 22, 3)
      transfer_out(security, -20, 4)
      third = trade(security, 10, 24, 5)
      sale = trade(security, -5, 25, 6)
      materialize(:forward)

      assert_equal [ third ], Trade.find(sale.entryable_id).lot_choices.to_a
      assert_not Trade.find(sale.entryable_id).update(lot_source_entry: first)
    end
  end

  # An opening lot has no acquisition, and an empty one (a clamp records
  # one) must not empty the list with it.
  test "an empty opening lot leaves the sale's choices alone" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMZ", 30)
      buy = trade(security, 10, 20, 2)
      materialize(:forward)
      HoldingLot.create!(account: @account, security: security, origin_security: security, qty: 0, currency: "USD", clamped: true)
      # Entered since the last sync, so no disposal is dated on or after it.
      sale = trade(security, -5, 25, 6)

      assert_equal [ buy ], Trade.find(sale.entryable_id).lot_choices.to_a
    end
  end

  test "a sale's held choice stays offered once its lot is sold out" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMH", 30)
      first = trade(security, 10, 20, 2)
      trade(security, -10, 25, 3)
      second = trade(security, 10, 22, 4)
      later_sale = Trade.find(trade(security, -5, 25, 6).entryable_id)
      later_sale.update_columns(lot_source_entry_id: first.id)
      materialize(:forward)

      assert_equal [ first, second ], later_sale.reload.lot_choices.to_a
    end
  end

  test "deleting the named acquisition clears the choice" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("NAMD", 30)
      twenty = trade(security, 40, 20, 4)
      sale = trade(security, -10, 25, 6)
      name_lot(sale, twenty)

      twenty.destroy!

      assert_nil Trade.find(sale.entryable_id).lot_source_entry_id
    end
  end

  test "fifo consumes the oldest lot first" do
    travel_to TODAY do
      average = example(method: "average")
      fifo = example(method: "fifo")

      assert_equal [ 392, BigDecimal("15.2") ], average
      assert_equal 520, fifo.first, "basis 40 x $12 = $480"
      assert_in_delta BigDecimal("17.3333"), fifo.last, BigDecimal("0.0001")
    end
  end

  test "fifo sale crossing two lots" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("FIFB", 30)
      trade(security, 60, 12, 2)
      trade(security, 40, 20, 3)
      sale = trade(security, -70, 25, 6)
      materialize(:forward)

      assert_equal 1750 - 920, gain(sale), "60 x $12 + 10 x $20 = $920"
      assert_equal 920, HoldingLotDisposal.where(sale_entry: sale).sum("qty * unit_cost")
    end
  end

  # A same-day round trip from a flat position, with the sale entered before
  # the purchase. Entry order stands, so the sale runs short, and the purchase
  # that covers it prices it.
  test "under fifo a sale entered ahead of the day's purchase is priced at that purchase" do
    travel_to TODAY do
      gains = %w[average fifo].map do |method|
        setup_account(method: method)
        security = priced_security("FIFD#{method[0]}", 30)
        sale = trade(security, -10, 250, 5)
        buy = trade(security, 10, 200, 5)
        entered_in_order(sale, buy)
        materialize(:forward)
        gain(sale)
      end

      assert_equal [ 500, 500 ], gains, "the fifo sale is covered by the day's 10 at $200"
    end
  end

  test "under fifo a short sale covered on a later day is measured against that cover" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("FIFL", 30)
      lot = trade(security, 5, 100, 2)
      sale = trade(security, -15, 220, 3)
      cover = trade(security, 10, 250, 7)
      materialize(:forward)

      assert_equal 3300 - (5 * 100 + 10 * 250), gain(sale), "5 from the lot at $100, 10 covered at $250"
      assert_equal [ [ lot.id, 5, 100 ], [ cover.id, 10, 250 ] ].sort_by(&:last),
        HoldingLotDisposal.where(sale_entry: sale).pluck(:lot_source_entry_id, :qty, :unit_cost)
          .map { |id, qty, cost| [ id, qty.to_i, cost.to_i ] }.sort_by(&:last)
    end
  end

  # Under average a sale entered ahead of the same day's purchase, from a flat
  # position, must not leave that purchase in the pool once the position is
  # back to zero, or the next purchase averages against it.
  test "under average a same-day round trip entered sale first leaves no cost behind" do
    travel_to TODAY do
      setup_account
      security = priced_security("AVGD", 30)
      sale = trade(security, -10, 250, 5)
      buy = trade(security, 10, 200, 5)
      entered_in_order(sale, buy)
      trade(security, 10, 300, 6)
      materialize(:forward)

      assert_equal 300, @account.holdings.find_by!(security: security, date: d(6)).avg_cost.amount
      assert_equal 500, gain(sale)
    end
  end

  test "under fifo a day's purchase entered first replays as before" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("FIFE", 30)
      buy = trade(security, 10, 200, 5)
      sale = trade(security, -10, 250, 5)
      entered_in_order(buy, sale)
      materialize(:forward)

      assert_equal 500, gain(sale)
    end
  end

  # Older lots still come first: only what the sale could not take from them is
  # left for a later purchase to cover.
  test "under fifo a sale entered ahead of the day's purchase still takes the oldest lot" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("FIFO", 30)
      trade(security, 10, 100, 2)
      sale = trade(security, -10, 250, 5)
      buy = trade(security, 10, 200, 5)
      entered_in_order(sale, buy)
      materialize(:forward)

      assert_equal 1500, gain(sale), "10 x ($250 - $100)"
      assert_equal [ [ 10, 200 ] ], @account.holding_lots.where(security: security).where("qty > 0").pluck(:qty, :unit_cost).map { |q, c| [ q.to_i, c.to_i ] }
    end
  end

  # Sold short in the morning and covered at a higher price later the same day.
  test "under fifo an intraday short sale is measured against the day's cover" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("FIFS", 30)
      sale = trade(security, -10, 200, 5)
      cover = trade(security, 10, 250, 5)
      entered_in_order(sale, cover)
      materialize(:forward)

      assert_equal(-500, gain(sale))
    end
  end

  test "average account figures unchanged after the method column exists" do
    travel_to TODAY do
      setup_account
      assert_equal "average", @account.cost_basis_method

      assert_no_difference "HoldingLotDisposal.count" do
        assert_equal [ 392, BigDecimal("15.2") ], example_on_account
      end
    end
  end

  # --- The avg-cost fallback on a fifo account --------------------------------

  test "a linked fifo account's current row falls back to the open lots" do
    travel_to TODAY do
      linked_example(method: "average")
      assert_nil current_row.cost_basis
      assert_equal BigDecimal("15.2"), fallback_cost(current_row), "average: the pool, unchanged"

      twenty, sale = linked_example(method: "fifo")
      assert_nil current_row.cost_basis, "the provider gives no cost, so the fallback answers"
      assert_in_delta BigDecimal("17.3333"), fallback_cost(current_row), BigDecimal("0.0001")

      name_lot(sale, twenty)
      materialize(:reverse)
      assert_equal 12, fallback_cost(current_row)
    end
  end

  test "a fifo row the lots cannot describe is unknown, not the pooled average" do
    travel_to TODAY do
      linked_example(method: "fifo")
      earlier = @account.holdings.find_by!(security: @security, date: d(9))
      earlier.update_columns(cost_basis: nil)
      assert_nil fallback_cost(earlier), "an earlier row: the lots are today's"

      lot = HoldingLot.derived.where(account: @account).where("qty > 0").first
      lot.update_columns(qty: lot.qty - 1)
      assert_nil fallback_cost(current_row), "lots out of partition"
    end
  end

  test "a sold-off transfer-in no longer blanks a fifo fallback" do
    travel_to TODAY do
      figures = %w[average fifo].map do |method|
        setup_account(method: method)
        link_account
        @security = priced_security("LFT#{method[0]}", 30)
        trade(@security, 10, 30, 2).entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
        trade(@security, 10, 12, 3)
        trade(@security, -10, 30, 5)
        @account.holdings.create!(security: @security, date: d(10), qty: 10, price: 30, amount: 300, currency: "USD",
          account_provider: @account_provider)
        materialize(:reverse)
        fallback_cost(current_row)
      end

      assert_equal [ nil, 12 ], figures
    end
  end

  test "an open transfer-in lot with no cost leaves the fifo fallback unknown" do
    travel_to TODAY do
      setup_account(method: "fifo")
      link_account
      @security = priced_security("LFU", 30)
      trade(@security, 10, 30, 2).entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
      trade(@security, 10, 12, 3)
      @account.holdings.create!(security: @security, date: d(10), qty: 20, price: 30, amount: 600, currency: "USD",
        account_provider: @account_provider)
      materialize(:reverse)

      assert_nil fallback_cost(current_row)
    end
  end

  test "units held before the first trade stay out of the fifo fallback, as they stay out of the book" do
    travel_to TODAY do
      build_reverse_fixture(pre_history: 5)
      materialize(:reverse)
      assert HoldingLot.opening.where(account: @account).sole.qty.positive?, "1 of the 5 is still open"

      assert_equal 150, fallback_cost(current_row)
      assert_equal 150, @account.holdings.find_by!(security: @security, date: d(9)).cost_basis, "the calculators' figure"
    end
  end

  test "a position no trade bought into takes no cost from its opening lot" do
    travel_to TODAY do
      setup_account(method: "fifo")
      link_account
      @security = priced_security("HELD", 30)
      [ [ 8, 10, 8 ], [ 10, 20, nil ] ].each do |day, qty, cost|
        @account.holdings.create!(security: @security, date: d(day), qty: qty, price: 30, amount: qty * 30, currency: "USD",
          account_provider: @account_provider, cost_basis: cost, cost_basis_source: ("provider" if cost))
      end
      materialize(:reverse)
      assert_equal 8, HoldingLot.opening.where(account: @account).sole.unit_cost

      assert_nil fallback_cost(current_row), "nothing knows what the other 10 cost"
    end
  end

  test "a method change marks the lots of an account with only opening lots too" do
    travel_to TODAY do
      setup_account(method: "fifo")
      @account.update!(cost_basis_method: "hifo")
      assert_not @account.reload.lots_outdated?, "nothing has been calculated"

      link_account
      @security = priced_security("OPEN", 30)
      trade(@security, -10, 25, 6)
      @account.holdings.create!(security: @security, date: d(10), qty: 10, price: 30, amount: 300, currency: "USD", account_provider: @account_provider)
      materialize(:reverse)
      @account.update!(cost_basis_method: "lifo")

      assert_predicate @account.reload, :lots_outdated?
    end
  end

  test "a clamped fifo position stays unknown" do
    travel_to TODAY do
      setup_account(method: "fifo")
      link_account
      @security = priced_security("LFK", 30)
      trade(@security, 5, 100, 2)
      trade(@security, 5, 150, 3)
      @account.holdings.create!(security: @security, date: d(10), qty: 3, price: 30, amount: 90, currency: "USD",
        account_provider: @account_provider)
      materialize(:reverse)
      assert HoldingLot.where(account: @account, clamped: true).exists?

      assert_nil fallback_cost(current_row)
    end
  end

  test "realized gain reads the persisted consumption, not the post-sale snapshot" do
    travel_to TODAY do
      setup_account(method: "fifo")
      sale = example_trades
      materialize(:forward)
      snapshot_basis = @account.holdings.find_by!(security: @security, date: d(6)).avg_cost.amount * 40

      assert_in_delta 1000 - snapshot_basis, BigDecimal("306.67"), BigDecimal("0.01"), "the snapshot holds what remains"
      assert_equal 520, gain(sale)
    end
  end

  test "foreign-currency lot: basis at acquisition-date rate, proceeds at sale-date rate" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("FIFE", 30)
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: d(2), rate: 1.5)
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: d(6), rate: 2)
      create_trade(security, account: @account, qty: 10, price: 100, date: d(2), currency: "EUR")
      sale = create_trade(security, account: @account, qty: -10, price: 130, date: d(6), currency: "EUR")
      materialize(:forward)

      assert_equal Money.new(1500, "USD"), HoldingLotDisposal.find_by!(sale_entry: sale).then { |d| Money.new(d.qty * d.unit_cost, d.currency) }
      assert_equal 2600 - 1500, gain(sale), "not 2600 - 2000, the basis at the sale-date rate"
    end
  end

  test "missing sale-date rate still reports :missing_exchange_rate" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("FIFM", 30)
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: d(2), rate: 1.5)
      create_trade(security, account: @account, qty: 10, price: 100, date: d(2), currency: "EUR")
      sale = create_trade(security, account: @account, qty: -10, price: 130, date: d(6), currency: "EUR")
      materialize(:forward)
      assert HoldingLotDisposal.exists?(sale_entry: sale), "the lot side is known"

      trade = Trade.find(sale.entryable_id)
      assert_nil trade.realized_gain_loss
    end
  end

  test "a sale that consumes the opening lot has an unknown basis" do
    travel_to TODAY do
      build_reverse_fixture(pre_history: 2)
      materialize(:reverse)

      trade = Trade.find(@sale.entryable_id)
      assert_nil trade.realized_gain_loss
      assert_equal [ [ nil, 2 ], [ @first.id, 2 ] ],
        HoldingLotDisposal.where(sale_entry: @sale).map { |d| [ d.lot_source_entry_id, d.qty ] }.sort_by { |id, _| id.to_s }
    end
  end

  test "a materialization scoped to one security restates only that security's disposals" do
    travel_to TODAY do
      setup_account(method: "fifo")
      kept, restated = priced_security("FIFK", 30), priced_security("FIFS", 30)
      [ kept, restated ].each { |security| trade(security, 10, 12, 2) }
      kept_sale = trade(kept, -4, 25, 5)
      restated_sale = trade(restated, -4, 25, 5)
      materialize(:forward)
      kept_ids = HoldingLotDisposal.where(sale_entry: kept_sale).pluck(:id)

      restated_sale.entryable.update!(qty: -6)
      Holding::Materializer.new(@account.reload, strategy: :forward, security_ids: [ restated.id ]).materialize_holdings

      assert_equal kept_ids, HoldingLotDisposal.where(sale_entry: kept_sale).pluck(:id)
      assert_equal [ 6 ], HoldingLotDisposal.where(sale_entry: restated_sale).pluck(:qty)
    end
  end

  # --- The partition guard ----------------------------------------------------

  # The snapshot is the open lots' mean after the sale, not what the sale
  # consumed, so under fifo a sale its lot records do not cover has an unknown
  # gain rather than one priced off the snapshot.
  test "unlink, forward sync, then read: lots out of partition leave a fifo gain unknown" do
    travel_to TODAY do
      # 6 units before the trades: the sale takes 4 of them, and 2 stay open.
      build_reverse_fixture(pre_history: 6)
      materialize(:reverse)
      assert_nil Trade.find(@sale.entryable_id).realized_gain_loss
      @account_provider.destroy!
      materialize(:forward)

      assert_equal 16, @account.holdings.find_by!(security: @security, date: d(10)).qty
      assert_equal 18, HoldingLot.where(security: @security).sum(:qty), "the retained opening lot's 2"
      assert_equal 400, HoldingLotDisposal.where(sale_entry: @sale).sum("qty * unit_cost"), "the forward run's record"

      assert_nil gain(@sale), "not the snapshot's $650, which is not what the sale consumed"
    end
  end

  test "lots in partition are read" do
    travel_to TODAY do
      build_reverse_fixture(pre_history: 0)
      materialize(:reverse)

      assert_equal 16, HoldingLot.where(security: @security).sum(:qty)
      assert_equal 650, @account.holdings.find_by!(security: @security, date: d(5)).avg_cost.amount * 4
      assert_equal 4 * 300 - 400, gain(@sale), "the lot record, not the snapshot's $650"
    end
  end

  test "lots short of the holding leave a fifo gain unknown" do
    travel_to TODAY do
      build_reverse_fixture(pre_history: 0)
      materialize(:reverse)
      lot = HoldingLot.where(security: @security).where("qty >= 2").order(:id).first
      lot.update_columns(qty: lot.qty - 2)

      assert_equal 14, HoldingLot.where(security: @security).sum(:qty), "2 short of the holding's 16"
      assert_nil gain(@sale), "neither the lot record's $400 nor the snapshot's $650"
    end
  end

  # --- HIFO and LIFO -----------------------------------------------------------
  # The worked example: 100 bought at $10, then 50 at $30; 120 sold at $25.

  test "under hifo the book consumes the highest-cost lot first" do
    book = Holding::LotBook.new(method: "hifo")
    book.apply(BigDecimal("10"), 100, source_id: "cheap")
    book.apply(BigDecimal("30"), 50, source_id: "dear")

    book.apply(BigDecimal("25"), -120, source_id: "sale")

    assert_equal [ [ "dear", 50, 30 ], [ "cheap", 70, 10 ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }
    assert_equal [ [ "cheap", 30 ] ], book.lots.map { |lot| [ lot.source_id, lot.qty ] }
    assert_equal 10, book.average_cost, "the open lot's cost, not the pool's"
  end

  test "under lifo the book consumes the newest lot first" do
    orders = %w[fifo hifo lifo].to_h do |method|
      book = Holding::LotBook.new(method: method)
      book.apply(BigDecimal("10"), 100, source_id: "first")
      book.apply(BigDecimal("30"), 50, source_id: "second")
      book.apply(BigDecimal("5"), 20, source_id: "third")
      book.apply(BigDecimal("25"), -120, source_id: "sale")
      [ method, book.disposals.map { |d| [ d.lot_source_id, d.qty ] } ]
    end

    assert_equal [ [ "third", 20 ], [ "second", 50 ], [ "first", 50 ] ], orders["lifo"]
    assert_equal [ [ "second", 50 ], [ "first", 70 ] ], orders["hifo"]
    assert_equal [ [ "first", 100 ], [ "second", 20 ] ], orders["fifo"]
  end

  test "under hifo lots of equal cost are consumed oldest first" do
    book = Holding::LotBook.new(method: "hifo")
    book.apply(BigDecimal("20"), 10, source_id: "older")
    book.apply(BigDecimal("20"), 10, source_id: "newer")

    book.apply(BigDecimal("25"), -15, source_id: "sale")

    assert_equal [ [ "older", 10 ], [ "newer", 5 ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty ] }
  end

  test "under hifo a lot of unknown cost is consumed first, so the sale's cost is unknown" do
    book = Holding::LotBook.new(method: "hifo")
    book.add_unknown(10, source_id: "transfer")
    book.apply(BigDecimal("12"), 10, source_id: "cheap")
    book.apply(BigDecimal("30"), 10, source_id: "dear")

    book.apply(BigDecimal("25"), -5, source_id: "first_sale")
    assert_equal [ [ "transfer", 5, nil ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }
    assert book.unknown_cost?, "5 of the transfer are still open"

    book.apply(BigDecimal("25"), -10, source_id: "second_sale")
    assert_equal [ [ "transfer", 5 ], [ "dear", 5 ] ],
      book.disposals.select { |d| d.sale_id == "second_sale" }.map { |d| [ d.lot_source_id, d.qty ] }
    assert_not book.unknown_cost?
  end

  test "under hifo a sale naming a lot consumes it first, then the highest cost" do
    book = Holding::LotBook.new(method: "hifo")
    book.apply(BigDecimal("12"), 60, source_id: "cheap")
    book.apply(BigDecimal("20"), 40, source_id: "dear")
    book.apply(BigDecimal("15"), 10, source_id: "middle")

    book.apply(BigDecimal("25"), -70, source_id: "sale", lot_source_id: "cheap")

    assert_equal [ [ "cheap", 60 ], [ "dear", 10 ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty ] }
  end

  test "under hifo a sale beyond the open lots records the excess at an unknown cost" do
    book = Holding::LotBook.new(method: "hifo")
    book.apply(BigDecimal("12"), 5, source_id: "buy")

    book.apply(nil, -8, source_id: "sale")

    assert_equal [ [ "buy", 5, 12 ], [ nil, 3, nil ] ], book.disposals.map { |d| [ d.lot_source_id, d.qty, d.unit_cost ] }
    assert_equal 3, book.shortfall
  end

  test "under hifo a split keeps an older shortfall ahead of a later sale's" do
    book = Holding::LotBook.new(method: "hifo")
    book.apply(nil, -2, source_id: "s1")
    book.apply(nil, -2, source_id: "s2")
    book.split(Rational(1, 3))
    book.apply(BigDecimal("30"), 10, source_id: "cover")

    book.apply(nil, -20, source_id: "s3")
    book.apply(BigDecimal("10"), 20, source_id: "b2")

    s3 = book.disposals.select { |d| d.sale_id == "s3" }
    assert_equal %w[cover b2], s3.map(&:lot_source_id)
    assert_equal 20, s3.sum(&:qty)
  end

  test "the worked example realizes $600 less under hifo than fifo, forward and reverse" do
    travel_to TODAY do
      %i[forward reverse].each do |strategy|
        gains = %w[fifo hifo].to_h do |method|
          setup_account(method: method)
          @security = priced_security("HWE#{strategy.to_s[0]}#{method[0]}", 30)
          cheap = trade(@security, 100, 10, 2)
          dear = trade(@security, 50, 30, 3)
          sale = trade(@security, -120, 25, 5)
          if strategy == :reverse
            link_account
            @account.holdings.create!(security: @security, date: d(10), qty: 30, price: 30, amount: 900, currency: "USD",
              account_provider: @account_provider)
          end
          materialize(strategy)
          if method == "hifo"
            assert_equal [ [ dear.id, 50, 30 ], [ cheap.id, 70, 10 ] ],
              HoldingLotDisposal.where(sale_entry: sale).order(:unit_cost).reverse.map { |d| [ d.lot_source_entry_id, d.qty, d.unit_cost ] },
              strategy
            assert_equal 10, @account.holdings.find_by!(security: @security, date: d(9)).cost_basis, strategy
          end
          [ method, gain(sale) ]
        end

        assert_equal({ "fifo" => 1400, "hifo" => 800 }, gains, strategy)
      end
    end
  end

  test "lifo realizes the newest lot first through the calculators" do
    travel_to TODAY do
      gains = %w[fifo hifo lifo].to_h do |method|
        setup_account(method: method)
        @security = priced_security("LWE#{method[0]}", 30)
        trade(@security, 100, 10, 2)
        trade(@security, 50, 30, 3)
        trade(@security, 20, 5, 4)
        sale = trade(@security, -120, 25, 5)
        materialize(:forward)
        [ method, [ gain(sale), avg_cost_on(d(10)) ] ]
      end

      # Proceeds $3,000. fifo sells 100 x $10 + 20 x $30, leaving 30 x $30 and
      # 20 x $5; hifo 50 x $30 + 70 x $10, leaving 30 x $10 and 20 x $5; lifo
      # 20 x $5 + 50 x $30 + 50 x $10, leaving 50 x $10.
      assert_equal({ "fifo" => [ 1400, 20 ], "hifo" => [ 800, 8 ], "lifo" => [ 900, 10 ] }, gains)
    end
  end

  # 10 shares from before the history, 10 bought at $20, 10 sold. Fifo and hifo
  # leave the ten bought, at $20; lifo leaves the ten from before, whose cost
  # nothing knows, and average has no priced share left either.
  test "switching to a method that leaves only the opening lot clears the cost, as a fresh calculation does" do
    travel_to TODAY do
      [ %w[fifo lifo], %w[hifo lifo], %w[fifo average], %w[hifo average] ].each do |from, to|
        opening_position(method: from, sold: 10)
        materialize(:reverse)
        assert_equal [ 20, "calculated" ], stored_cost_on(d(9)), from

        @account.update!(cost_basis_method: to)
        materialize(:reverse)
        switched = stored_costs

        opening_position(method: to, sold: 10)
        materialize(:reverse)
        assert_equal stored_costs, switched, "#{from} to #{to}"
        assert_equal [ nil, nil ], stored_cost_on(d(9)), to
      end
    end
  end

  # The figure covers the units from before the history as well as the bought ones.
  test "an opening lot the user costed keeps that cost when it is all that is left" do
    travel_to TODAY do
      %w[lifo fifo].each do |method|
        opening_position(method: "fifo", sold: 10)
        materialize(:reverse)
        @account.holdings.find_by!(security: @security, date: d(5)).set_manual_cost_basis!(12)
        materialize(:reverse)

        @account.update!(cost_basis_method: method)
        2.times { materialize(:reverse) }

        assert_equal [ 12, "calculated" ], stored_cost_on(d(9)), method
        assert_equal 12, fallback_cost(current_row), "#{method}: the provider's row, which stores none"
      end

      @account.holdings.find_by!(security: @security, date: d(5)).set_manual_cost_basis!(0)
      2.times { materialize(:reverse) }
      assert_equal 0, fallback_cost(current_row), "a zero the user set is a cost"
    end
  end

  test "a sale edited to leave only the opening lot clears the cost without a switch" do
    travel_to TODAY do
      %w[lifo average].each do |method|
        sale = opening_position(method: method, sold: 5)
        materialize(:reverse)
        assert_equal [ 20, "calculated" ], stored_cost_on(d(9)), method

        sale.entryable.update!(qty: -10)
        @account.holdings.find_by!(security: @security, date: d(10)).update!(qty: 10, amount: 300)
        materialize(:reverse)

        assert_equal [ nil, nil ], stored_cost_on(d(9)), method
      end
    end
  end

  test "an opening lot beside a bought one leaves the bought lot's cost standing" do
    travel_to TODAY do
      %w[average fifo hifo lifo].each do |method|
        opening_position(method: method, sold: 5)
        2.times { materialize(:reverse) }

        assert_equal [ 20, "calculated" ], stored_cost_on(d(9)), method
      end
    end
  end

  test "a position sold out has no cost, and is not marked as one of unknown cost" do
    travel_to TODAY do
      %w[average lifo].each do |method|
        opening_position(method: method, sold: 20)
        rows = Holding::Materializer.new(@account.reload, strategy: :reverse).materialize_holdings
          .select { |row| row.security_id == @security.id && row.date >= d(6) }

        assert_equal [ [ 0, nil, false ] ], rows.map { |row| [ row.qty, row.cost_basis, row.cost_basis_unknown ] }.uniq, method
      end
    end
  end

  # The old figure is never shown after the switch: the cost is unknown for one
  # sync, then the figure an earlier provider snapshot gave stands in for it.
  test "a provider's earlier cost replaces the cleared one at the next sync" do
    travel_to TODAY do
      opening_position(method: "fifo", sold: 10, provider_day: 8, provider_cost: 18)
      materialize(:reverse)
      assert_equal [ 20, "calculated" ], stored_cost_on(d(9))

      @account.update!(cost_basis_method: "lifo")
      seen = Array.new(2) { materialize(:reverse) && stored_cost_on(d(9)) }

      assert_equal [ [ nil, nil ], [ 18, "provider" ] ], seen
    end
  end

  # --- A method changed under a running sync ----------------------------------

  test "a run that started on the old method leaves no disposals after a switch" do
    travel_to TODAY do
      sale = worked_example(method: "fifo")
      running = Holding::Materializer.new(Account.find(@account.id), strategy: :forward)
      account_id = @account.id
      # Saved after the run has calculated, before it stores what it found.
      running.define_singleton_method(:persist_lots) do
        Account.find(account_id).update!(cost_basis_method: "hifo")
        super()
      end
      running.materialize_holdings

      assert_empty HoldingLotDisposal.where(account: @account)
      assert_nil gain(sale), "unknown, not fifo's 1,400"

      materialize(:forward)
      assert_equal 800, gain(sale)
    end
  end

  # The old method's lots say nothing about what is open under the new one.
  test "a sale takes no new lot choice between a method change and the sync that recalculates" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("PEND", 30)
      ten, thirty, twenty = trade(security, 2, 10, 2), trade(security, 3, 30, 3), trade(security, 2, 20, 4)
      first = trade(security, -3, 25, 5)
      sale = trade(security, -1, 25, 6)
      recalculate
      assert_equal [ thirty, twenty ], lot_choices(sale)

      @account.update!(cost_basis_method: "hifo")
      [ first, sale ].each { |entry| assert_empty lot_choices(entry) }
      assert_not Trade.find(sale.entryable_id).update(lot_source_entry: thirty)

      recalculate
      assert_equal [ ten, thirty, twenty ], lot_choices(first)
      assert_equal [ ten, twenty ], lot_choices(sale)
      name_lot(sale, ten)
      recalculate
      assert_equal [ ten.id ], HoldingLotDisposal.where(sale_entry: sale).pluck(:lot_source_entry_id)
    end
  end

  test "a choice saved before a method change is the only one until the sync" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("KEEP", 30)
      trade(security, 2, 10, 2)
      later = trade(security, 2, 20, 3)
      sale = trade(security, -1, 25, 5)
      name_lot(sale, later)
      recalculate
      assert_equal 2, lot_choices(sale).size

      @account.update!(cost_basis_method: "hifo")

      assert_equal [ later ], lot_choices(sale)
    end
  end

  test "a sale after a transfer out waits for the sync too, and only after a method change" do
    travel_to TODAY do
      setup_account(method: "fifo")
      security = priced_security("MOVE", 30)
      first, second = trade(security, 10, 10, 2), trade(security, 10, 20, 3)
      transfer_out(security, -10, 5)
      sale = trade(security, -5, 25, 6)
      assert_equal [ first, second ], lot_choices(sale), "not synced yet"
      recalculate
      assert_equal [ second ], lot_choices(sale)

      @account.update!(cost_basis_method: "lifo")
      assert_empty lot_choices(sale)

      recalculate
      assert_equal [ first ], lot_choices(sale)
    end
  end

  test "a method changed and changed back still waits for the sync" do
    travel_to TODAY do
      sale = worked_example(method: "fifo")
      recalculate

      @account.update!(cost_basis_method: "hifo")
      @account.update!(cost_basis_method: "fifo")
      assert_empty lot_choices(sale)

      recalculate
      assert_equal 2, lot_choices(sale).size
    end
  end

  test "recalculating one security does not end the wait" do
    travel_to TODAY do
      sale = worked_example(method: "fifo")
      recalculate
      @account.update!(cost_basis_method: "hifo")

      Balance::Materializer.new(@account.reload, strategy: :forward, security_ids: [ @security.id ]).materialize_balances

      assert_empty lot_choices(sale)
    end
  end

  test "a run keeps its disposals when only another field was saved under it" do
    travel_to TODAY do
      sale = worked_example(method: "fifo")
      running = Holding::Materializer.new(Account.find(@account.id), strategy: :forward)
      account_id = @account.id
      running.define_singleton_method(:persist_lots) do
        Account.find(account_id).update!(name: "Renamed")
        super()
      end
      running.materialize_holdings

      assert_equal 1400, gain(sale)
    end
  end

  test "switching average to hifo and back restates the sale's gain" do
    travel_to TODAY do
      setup_account(method: "average")
      @security = priced_security("HSW", 30)
      trade(@security, 100, 10, 2)
      trade(@security, 50, 30, 3)
      sale = trade(@security, -120, 25, 5)

      gains = %w[average hifo average].map do |method|
        @account.update!(cost_basis_method: method)
        materialize(:forward)
        gain(sale)
      end

      # The average sale is priced off the stored average cost, $16.6667.
      assert_equal [ BigDecimal("999.996"), 800, BigDecimal("999.996") ], gains
    end
  end

  test "a transfer-in sold under hifo leaves the remaining position's basis known, forward and reverse" do
    travel_to TODAY do
      %i[forward reverse].each do |strategy|
        setup_account(method: "hifo")
        security = priced_security("HIFT#{strategy.to_s[0]}", 30)
        trade(security, 10, 30, 2).entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
        trade(security, 10, 12, 3)
        trade(security, -10, 30, 5)
        if strategy == :reverse
          link_account
          @account.holdings.create!(security: security, date: d(10), qty: 10, price: 30, amount: 300, currency: "USD", account_provider: @account_provider)
        end
        materialize(strategy)

        assert_equal 12, @account.holdings.find_by!(security: security, date: d(9)).cost_basis, strategy
      end
    end
  end

  # A buy with no rate for its day is a lot of unknown cost, as a transfer-in
  # is, while the pool stays unknown until the position closes.
  test "a buy with no rate sold under hifo leaves the remaining position's basis known, forward and reverse" do
    travel_to TODAY do
      ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
      %i[forward reverse].each do |strategy|
        setup_account(method: "hifo")
        security = priced_security("HIFR#{strategy.to_s[0]}", 30)
        create_trade(security, account: @account, qty: 10, price: 45, currency: "EUR", date: d(2))
        trade(security, 10, 12, 3)
        trade(security, -10, 30, 5)
        if strategy == :reverse
          link_account
          @account.holdings.create!(security: security, date: d(10), qty: 10, price: 30, amount: 300, currency: "USD", account_provider: @account_provider)
        end
        materialize(strategy)

        assert_equal 12, @account.holdings.find_by!(security: security, date: d(9)).cost_basis, strategy
      end
    end
  end

  test "a linked hifo account's current row falls back to the open lots" do
    travel_to TODAY do
      linked_example(method: "hifo")
      assert_nil current_row.cost_basis, "the provider gives no cost, so the fallback answers"

      # 60 at $12 and 40 at $20, 40 sold from the $20 lot: 60 at $12 are left.
      assert_equal 12, fallback_cost(current_row)
      Holding.preload_avg_costs([ fresh = Holding.find(current_row.id) ])
      assert_equal 12, fresh.avg_cost.amount, "the batch answers as the holding does"
    end
  end

  test "a hifo sale its lot records do not cover has an unknown gain" do
    travel_to TODAY do
      build_reverse_fixture(pre_history: 0, method: "hifo")
      materialize(:reverse)
      assert_equal 4 * 300 - 4 * 200, gain(@sale), "the $200 lot"

      lot = HoldingLot.where(security: @security).where("qty >= 2").order(:id).first
      lot.update_columns(qty: lot.qty - 2)
      assert_nil gain(@sale), "not priced off the snapshot"
    end
  end

  test "a sale in a hifo or lifo account can name an earlier acquisition" do
    travel_to TODAY do
      %w[hifo lifo].each do |method|
        setup_account(method: method)
        security = priced_security("NAMH#{method[0]}", 30)
        earlier = trade(security, 40, 20, 4)
        sale = Trade.find(trade(security, -10, 25, 6).entryable_id)

        assert_equal [ earlier ], sale.lot_choices.to_a, method
        assert sale.update(lot_source_entry: earlier), method
      end
    end
  end

  private
    def d(day)
      Date.new(2024, 6, day)
    end

    # A book holding "named", 5 units at $20 and 5 at $10, and "other", 5 at
    # $30 and entered later, bought in `order`.
    def book_with_split_lot(method, order: %w[named other])
      book = Holding::LotBook.new(method: method)
      lots = { "named" => [ BigDecimal("10"), 10 ], "other" => [ BigDecimal("30"), 5 ] }
      order.each { |source_id| book.apply(*lots.fetch(source_id), source_id: source_id) }
      book.restate(BigDecimal("20"), held_qty: 15, covered_qty: 5) { |lot| lots.keys.index(lot.source_id) }
      book
    end

    def setup_account(method: "average")
      @family = families(:empty)
      @account = @family.accounts.create!(name: "Lots", balance: 20000, cash_balance: 20000, currency: "USD",
        accountable: Investment.new, cost_basis_method: method)
    end

    def link_account
      coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
      @account_provider = AccountProvider.create!(account: @account, provider: coinstats_account)
    end

    def priced_security(ticker, price)
      security = Security.create!(ticker: ticker, name: ticker)
      Security::Price.insert_all((d(1)..d(10)).map { |date| { security_id: security.id, date: date, price: price, currency: "USD" } })
      security
    end

    def trade(security, qty, price, day)
      create_trade(security, account: @account, qty: qty, price: price, date: d(day))
    end

    def example_trades
      @security = priced_security("FIF#{@account.cost_basis_method[0]}", 30)
      trade(@security, 60, 12, 2)
      trade(@security, 40, 20, 4)
      trade(@security, -40, 25, 6)
    end

    # [realized gain of the sale, average cost of what remains]
    def example(method:)
      setup_account(method: method)
      example_on_account
    end

    def example_on_account
      sale = example_trades
      materialize(:forward)
      [ gain(sale), @account.holdings.find_by!(security: @security, date: d(10)).avg_cost.amount ]
    end

    # A linked fifo account holding `pre_history` units from before its first
    # imported trade: 10 bought at $100, 10 at $200, then 4 sold at $300.
    def build_reverse_fixture(pre_history:, method: "fifo")
      setup_account(method: method)
      link_account
      @security = priced_security("FIFR", 30)
      @first = trade(@security, 10, 100, 3)
      trade(@security, 10, 200, 4)
      @sale = trade(@security, -4, 300, 5)
      qty = 16 + pre_history
      @account.holdings.create!(security: @security, date: d(10), qty: qty, price: 30, amount: qty * 30, currency: "USD",
        account_provider: @account_provider)
    end

    # A linked account with 10 units from before its history, 10 bought at $20
    # and `sold` sold at $25. Returns the sale.
    def opening_position(method:, sold:, provider_day: 10, provider_cost: nil)
      setup_account(method: method)
      link_account
      @security = priced_security("OPN#{SecureRandom.hex(3)}", 30)
      trade(@security, 10, 20, 4)
      sale = trade(@security, -sold, 25, 6)
      @account.holdings.create!(security: @security, date: d(provider_day), qty: 20 - sold, price: 30, amount: 30 * (20 - sold),
        currency: "USD", account_provider: @account_provider, cost_basis: provider_cost, cost_basis_source: ("provider" if provider_cost))
      sale
    end

    # 100 at $10, 50 at $30, then 120 sold at $25: 1,400 under fifo, 800 under hifo.
    def worked_example(method:)
      setup_account(method: method)
      @security = priced_security("RUN#{SecureRandom.hex(3)}", 30)
      trade(@security, 100, 10, 2)
      trade(@security, 50, 30, 3)
      trade(@security, -120, 25, 5)
    end

    def stored_costs
      @account.holdings.where(security: @security).order(:date).pluck(:date, :cost_basis, :cost_basis_source)
    end

    def stored_cost_on(date)
      stored_costs.assoc(date).drop(1)
    end

    # What an account sync does with the holdings and balances.
    def recalculate
      Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances
    end

    def lot_choices(sale)
      Trade.find(sale.entryable_id).lot_choices.to_a
    end

    def materialize(strategy)
      Holding::Materializer.new(@account.reload, strategy: strategy).materialize_holdings
    end

    def gain(entry)
      Trade.find(entry.entryable_id).realized_gain_loss&.value&.amount
    end

    # The clock is frozen, so entries made one after another share a created_at
    # and the replay would order them by id; set the order they were entered.
    def entered_in_order(*entries)
      entries.each_with_index { |entry, index| entry.update_columns(created_at: TODAY + index.seconds) }
    end

    def transfer_out(security, qty, day)
      entry = trade(security, qty, 25, day)
      entry.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
      entry
    end

    def name_lot(sale, lot)
      Trade.find(sale.entryable_id).update!(lot_source_entry: lot)
    end

    def avg_cost_on(date)
      @account.holdings.find_by!(security: @security, date: date).avg_cost.amount
    end

    # The Example on a linked account whose provider holds the remaining 60
    # and gives no cost for them.
    def linked_example(method:)
      setup_account(method: method)
      link_account
      @security = priced_security("LFX#{method[0]}", 30)
      trade(@security, 60, 12, 2)
      twenty = trade(@security, 40, 20, 4)
      sale = trade(@security, -40, 25, 6)
      @account.holdings.create!(security: @security, date: d(10), qty: 60, price: 30, amount: 1800, currency: "USD",
        account_provider: @account_provider)
      materialize(:reverse)
      [ twenty, sale ]
    end

    def current_row
      @account.holdings.find_by!(security: @security, date: d(10))
    end

    # Holding#avg_cost on a fresh copy, so no earlier answer is reused.
    def fallback_cost(holding)
      Holding.find(holding.id).avg_cost&.amount
    end
end
