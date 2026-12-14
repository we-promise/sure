require "test_helper"

class ReceiptScan::MatcherTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @account = accounts(:depository)
    @date = Date.current - 5.days
    @total = BigDecimal("437.21")
    @scan = receipt_scans(:processing)
    @placeholder = add_entry(amount: 0, date: Date.current, extra: { "receipt" => { "status" => "processing" } })
    @scan.update!(linked_transaction: @placeholder.entryable)
  end

  test "skips cash" do
    assert_equal :skip, match(payment_method: "cash").kind
  end

  test "skips a receipt paid partly in cash, whose total is not the card charge" do
    add_entry(date: @date)

    assert_equal :skip, match(payment_method: "mixed").kind
  end

  test "skips invoice" do
    assert_equal :skip, match(document_kind: "invoice").kind
  end

  test "skips currency mismatch" do
    assert_equal :skip, match(currency: "EUR").kind
  end

  test "skips a zero total" do
    assert_equal :skip, match(total: BigDecimal("0")).kind
  end

  test "matches a refund to the bank's inflow of its total" do
    refund = add_entry(amount: -@total, date: @date + 1.day)

    result = match(total: -@total)

    assert_equal :single, result.kind
    assert_equal [ refund ], result.entries
  end

  test "single match within window" do
    bank = add_entry(date: @date + 2.days)

    result = match

    assert_equal :single, result.kind
    assert_equal [ bank ], result.entries
  end

  test "a transfer or card payment of the same amount is not the receipt's payment" do
    add_entry(date: @date + 1.day).entryable.update!(kind: "cc_payment")
    bank = add_entry(date: @date + 2.days)

    assert_equal [ bank ], match.entries
  end

  test "an entry the user excluded is not the receipt's payment" do
    add_entry(date: @date + 1.day).update!(excluded: true)

    assert_equal :none, match.kind
  end

  test "no match outside window" do
    add_entry(date: @date + 4.days)

    assert_equal :none, match.kind
  end

  test "matches a pending bank entry" do
    pending = add_entry(date: @date, extra: { "plaid" => { "pending" => true } })

    result = match

    assert_equal :single, result.kind
    assert_equal [ pending ], result.entries
  end

  test "a payment the user split is still the payment; its parts are not" do
    parent = add_entry(date: @date)
    parent.split!([ { name: "A", amount: @total, category_id: nil }, { name: "B", amount: 0, category_id: nil } ])

    result = match

    assert_equal :single, result.kind
    assert_equal [ parent ], result.entries
  end

  test "ambiguous with two candidates" do
    first = add_entry(date: @date)
    second = add_entry(date: @date + 1.day)

    result = match

    assert_equal :ambiguous, result.kind
    assert_equal [ first, second ].to_set, result.entries.to_set
  end

  test "flags identical earlier receipt" do
    earlier = add_entry(date: @date, extra: { "receipt" => { "status" => "completed" } })

    result = match

    assert_equal :duplicate_receipt, result.kind
    assert_equal [ earlier ], result.entries
  end

  test "flags a re-upload of a receipt already merged into a later bank entry" do
    merged = add_entry(date: @date + 2.days, extra: { "receipt" => { "status" => "completed", "date" => @date.iso8601 } })

    result = match

    assert_equal :duplicate_receipt, result.kind
    assert_equal [ merged ], result.entries
  end

  test "flags a cash receipt uploaded twice" do
    earlier = add_entry(date: @date, extra: { "receipt" => { "status" => "completed", "date" => @date.iso8601 } })

    result = match(payment_method: "cash")

    assert_equal :duplicate_receipt, result.kind
    assert_equal [ earlier ], result.entries
  end

  test "a card receipt is not the cash receipt of the same amount and day" do
    add_entry(date: @date, extra: { "receipt" => { "status" => "completed", "date" => @date.iso8601, "payment_method" => "cash" } })

    result = match(payment_method: "card")

    assert_equal :none, result.kind
    assert_empty result.entries
  end

  test "a receipt whose way of paying wasn't read is still the same receipt" do
    earlier = add_entry(date: @date, extra: { "receipt" => { "status" => "completed", "date" => @date.iso8601, "payment_method" => "unknown" } })

    result = match(payment_method: "card")

    assert_equal :duplicate_receipt, result.kind
    assert_equal [ earlier ], result.entries
  end

  test "a receipt still being read is not an earlier receipt of the payment" do
    add_entry(date: @date, extra: { "receipt" => { "status" => "processing" } })
    bank = add_entry(date: @date + 1.day)

    result = match

    assert_equal :single, result.kind
    assert_equal [ bank ], result.entries
  end

  test "a receipt whose reading isn't relied on doesn't rule out the bank's entry, until the user edits it" do
    unread = add_entry(date: @date, extra: { "receipt" => { "status" => "needs_review", "review_reasons" => [ { "reason" => "incomplete_reading" } ] } })
    bank = add_entry(date: @date + 1.day)

    assert_equal [ bank ], match.entries

    unread.update!(user_modified: true)

    assert_equal :duplicate_receipt, match.kind
  end

  test "a receipt from another seller is another purchase" do
    add_entry(date: @date, extra: { "receipt" => { "status" => "completed", "date" => @date.iso8601, "merchant" => "City Pharmacy" } })
    bank = add_entry(date: @date + 1.day)

    result = match(merchant: "Corner Grocer")

    assert_equal :single, result.kind
    assert_equal [ bank ], result.entries
  end

  test "a receipt from the same seller, however its name was read, is the same receipt" do
    earlier = add_entry(date: @date, extra: { "receipt" => { "status" => "completed", "date" => @date.iso8601, "merchant" => "CORNER GROCER Sp. z o.o." } })

    assert_equal [ earlier ], match(merchant: "Corner Grocer").entries
  end

  test "sellers are told apart by tax id when both readings have one" do
    add_entry(date: @date, extra: { "receipt" => { "status" => "completed", "date" => @date.iso8601, "merchant" => "Corner Grocer", "nip" => "1111111111" } })
    same = add_entry(date: @date, extra: { "receipt" => { "status" => "completed", "date" => @date.iso8601, "merchant" => "Grocer Ltd", "nip" => "2222222222" } })

    result = match(merchant: "Corner Grocer", nip: "2222222222")

    assert_equal :duplicate_receipt, result.kind
    assert_equal [ same ], result.entries
  end

  test "a stored receipt date PostgreSQL can't read doesn't fail the lookup" do
    add_entry(date: @date, extra: { "receipt" => { "status" => "completed", "date" => "1500-02-29" } })
    bank = add_entry(date: @date + 1.day)

    assert_equal [ bank ], match.entries
  end

  private
    def match(**overrides)
      extraction = build_receipt_extraction(**{ total: @total, date: @date, line_items: [] }.merge(overrides))
      ReceiptScan::Matcher.new(@scan, extraction).result
    end

    def add_entry(amount: @total, date:, extra: {})
      Entry.create!(
        account: @account, name: "Card payment", date:, currency: "USD", amount:,
        entryable: Transaction.new(extra:)
      )
    end
end
