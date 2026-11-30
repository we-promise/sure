require "test_helper"

class MoneyMoneyImport::UserdataTest < ActiveSupport::TestCase
  # The exact blob a real database stores for a category with no budget set.
  test "parses the length-prefixed format" do
    blob = "14:showInDiagrams,1:1,13:showInReports,1:0,"

    parsed = MoneyMoneyImport::Userdata.parse(blob)

    assert_equal({ "showInDiagrams" => "1", "showInReports" => "0" }, parsed)
  end

  test "reads a budget and its interval" do
    blob = "6:budget,8:100.0000,14:budgetInterval,1:0,"

    budget = MoneyMoneyImport::Userdata.budget(blob)

    assert_equal 100.0, budget[:amount]
    assert_equal 0, budget[:interval]
  end

  test "an unset budget is nil rather than zero" do
    blob = "6:budget,8:0.000000,14:budgetInterval,1:0,"

    assert_nil MoneyMoneyImport::Userdata.budget(blob)
  end

  test "keeps a 16-byte uuid intact" do
    uuid = (0..15).map(&:chr).join
    # "budget" is six bytes, so its length prefix is 6, not 4.
    blob = "4:uuid,16:#{uuid},6:budget,8:10.00000,"

    parsed = MoneyMoneyImport::Userdata.parse(blob)

    assert_equal uuid.b, parsed["uuid"].b
  end

  test "rejects a blob that is not in the format" do
    assert_raises(MoneyMoneyImport::Userdata::Malformed) do
      MoneyMoneyImport::Userdata.parse("not-a-blob")
    end
  end

  test "a blank blob has no entries" do
    assert_equal({}, MoneyMoneyImport::Userdata.parse(nil))
    assert_equal({}, MoneyMoneyImport::Userdata.parse(""))
  end
end
