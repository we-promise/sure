require "test_helper"

class EnableBankingItem::AccountMatcherTest < ActiveSupport::TestCase
  Record = Struct.new(:uid, :identification_hashes)

  def row(key, primary = "shared")
    { identification_hash: primary, identification_hashes: [ primary, key ], uid: "" }
  end

  def resolve(stored, rows)
    EnableBankingItem::AccountMatcher.new(stored, rows).each.map { |_, account, uid| [ account, uid ] }
  end

  test "blank session identifiers and reordered products are harmless" do
    assert_equal [ [ nil, "card" ], [ nil, "bank" ] ], resolve([], [ row("card"), row("bank") ])
  end

  test "one product remains after consent narrows" do
    card = Record.new("card", %w[shared card])
    bank = Record.new("bank", %w[shared bank])
    assert_equal [ [ card, "card" ] ], resolve([ bank, card ], [ row("card").transform_keys(&:to_s) ])
  end

  test "card-only consent does not replace a legacy bank sharing its primary hash" do
    bank = Record.new("shared", %w[shared bank])
    assert_equal [ [ nil, "card" ] ], resolve([ bank ], [ row("card") ])
  end

  test "a shared secondary hash alone cannot identify a new product" do
    first = Record.new("first", %w[first common])
    assert_equal [ [ nil, "second" ] ], resolve([ first ], [ row("common", "second") ])
  end

  test "a collapsed link follows its saved alternative and keeps its uid" do
    old = Record.new("shared", %w[shared bank])
    assert_equal [ [ nil, "card" ], [ old, "shared" ] ], resolve([ old ], [ row("card"), row("bank") ])
  end

  test "no fallback to session identifiers when all hashes collide" do
    assert_empty resolve([], [ row("same").merge(uid: "a"), row("same").merge(uid: "b") ])
    assert_empty resolve([], [ "a", { uid: "b" } ])
  end

  test "a common secondary hash cannot join two different IBANs" do
    old = Record.new("first", %w[first common])
    assert_equal [ [ old, "first" ], [ nil, "second" ] ], resolve([ old ], [ row("common", "first"), row("common", "second") ])
  end

  test "a legacy link without distinguishing evidence is not replaced" do
    old = Record.new("shared", [])
    assert_empty resolve([ old ], [ row("card"), row("bank") ])
  end

  test "ambiguous existing links are never overwritten" do
    a = Record.new("a", %w[shared a])
    b = Record.new("b", %w[shared b])
    assert_empty resolve([ a, b ], [ row("shared") ])
  end
end
