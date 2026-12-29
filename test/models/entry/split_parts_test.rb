require "test_helper"

class Entry::SplitPartsTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @entry = create_transaction(account: accounts(:depository), amount: 100, name: "Shop")
    @references = Entry::SplitReferences.for_user(@family, @user)
  end

  test "takes signed amounts, rounds them and defaults the name" do
    parts = parse([ { amount: "60.00004" }, { name: " Household ", amount: 39.99996 } ])

    assert_equal [ BigDecimal("60"), BigDecimal("40") ], parts.map { |p| p[:amount] }
    assert_equal [ "Shop", "Household" ], parts.map { |p| p[:name] }
  end

  test "falls back to the parent's name for a non-string name" do
    parts = parse([
      { name: [], amount: "40" }, { name: { a: 1 }, amount: "30" },
      { name: 123, amount: "20" }, { name: true, amount: "10" }
    ])

    assert_equal [ "Shop" ] * 4, parts.map { |p| p[:name] }
  end

  test "reads string-keyed hashes" do
    parts = parse([ { "amount" => "60", "category_id" => categories(:food_and_drink).id }, { "amount" => "40" } ])

    assert_equal categories(:food_and_drink).id, parts.first[:category_id]
  end

  test "gives magnitudes the parent's direction" do
    income = create_transaction(account: accounts(:depository), amount: -100, name: "Pay")

    parts = Entry::SplitParts.parse(
      [ { amount: "60" }, { amount: "40" } ], entry: income, references: @references, magnitudes: true
    )

    assert_equal [ BigDecimal("-60"), BigDecimal("-40") ], parts.map { |p| p[:amount] }
  end

  test "rejects negative magnitudes" do
    invalid = assert_raises(Entry::SplitParts::Invalid) do
      Entry::SplitParts.parse([ { amount: "-60" } ], entry: @entry, references: @references, magnitudes: true)
    end

    assert_equal :invalid_amount, invalid.code
    assert_equal 1, invalid.position
  end

  test "rejects extra decimals when exact" do
    invalid = assert_raises(Entry::SplitParts::Invalid) do
      Entry::SplitParts.parse([ { amount: "60.00001" } ], entry: @entry, references: @references, exact: true)
    end

    assert_equal :invalid_amount, invalid.code
  end

  test "rejects amounts at the column limit after rounding" do
    invalid = assert_raises(Entry::SplitParts::Invalid) { parse([ { amount: "999999999999999.99995" } ]) }

    assert_equal :amount_out_of_range, invalid.code
  end

  test "rejects non-numeric amounts" do
    [ nil, "", "abc", true, [ "1" ], "NaN", "Infinity" ].each do |amount|
      invalid = assert_raises(Entry::SplitParts::Invalid, amount.inspect) { parse([ { amount: amount } ]) }

      assert_equal :invalid_amount, invalid.code, amount.inspect
    end
  end

  test "reports unknown references with their kind and id" do
    foreign = categories(:food_and_drink).dup.tap { |c| c.family = families(:empty) }
    foreign.save!

    invalid = assert_raises(Entry::SplitParts::Invalid) do
      parse([ { amount: "60", category_id: foreign.id }, { amount: "40" } ])
    end

    assert_equal :unknown_reference, invalid.code
    assert_equal :category, invalid.kind
    assert_equal foreign.id, invalid.id
  end

  test "rejects non-string ids and tag lists" do
    [ { category_id: 1 }, { merchant_id: [ "x" ] }, { tag_ids: "x" }, { tag_ids: [ 1 ] } ].each do |ids|
      invalid = assert_raises(Entry::SplitParts::Invalid, ids.inspect) { parse([ { amount: "100", **ids } ]) }

      assert_equal :invalid_reference, invalid.code, ids.inspect
    end
  end

  test "only accepts JSON booleans for excluded when strict" do
    parts = Entry::SplitParts.parse(
      [ { amount: "60", excluded: true }, { amount: "40" } ], entry: @entry, references: @references, strict_booleans: true
    )
    assert_equal [ true, false ], parts.map { |p| p[:excluded] }

    invalid = assert_raises(Entry::SplitParts::Invalid) do
      Entry::SplitParts.parse([ { amount: "100", excluded: "true" } ], entry: @entry, references: @references, strict_booleans: true)
    end
    assert_equal :invalid_excluded, invalid.code
  end

  test "rejects an explicit null excluded when strict" do
    invalid = assert_raises(Entry::SplitParts::Invalid) do
      Entry::SplitParts.parse([ { "amount" => "100", "excluded" => nil } ], entry: @entry, references: @references, strict_booleans: true)
    end
    assert_equal :invalid_excluded, invalid.code
  end

  test "leaves excluded to the model's cast when not strict" do
    assert_equal "true", parse([ { amount: "100", excluded: "true" } ]).first[:excluded]
    assert_nil parse([ { amount: "100", excluded: [ "true" ] } ]).first[:excluded]
  end

  test "rejects an empty list and non-object parts" do
    assert_equal :invalid_splits, assert_raises(Entry::SplitParts::Invalid) { parse([]) }.code
    assert_equal :invalid_splits, assert_raises(Entry::SplitParts::Invalid) { parse(nil) }.code
    assert_equal :invalid_splits, assert_raises(Entry::SplitParts::Invalid) { parse([ "100" ]) }.code
  end

  test "accepts optional string notes and normalizes blank notes to nil" do
    parts = parse([
      { amount: "60", notes: "2 x Kids Socks - $12.99\nhttps://example.com/order/1" },
      { amount: "20", notes: "   " },
      { amount: "20", notes: nil }
    ])

    assert_equal [ "2 x Kids Socks - $12.99\nhttps://example.com/order/1", nil, nil ], parts.map { |p| p[:notes] }
  end

  test "rejects non-string notes" do
    [ 123, true, [ "note" ], { text: "note" } ].each do |notes|
      invalid = assert_raises(Entry::SplitParts::Invalid, notes.inspect) { parse([ { amount: "100", notes: notes } ]) }

      assert_equal :invalid_notes, invalid.code, notes.inspect
      assert_equal 1, invalid.position
    end
  end

  private
    def parse(raw)
      Entry::SplitParts.parse(raw, entry: @entry, references: @references)
    end
end
