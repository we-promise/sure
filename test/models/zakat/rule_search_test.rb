require "test_helper"

class Zakat::RuleSearchTest < ActiveSupport::TestCase
  def ids(query) = Zakat::RuleSearch.new(query).results.map(&:id)

  test "finds the jewelry rule for a question in Arabic" do
    assert_equal "R10", ids("المرأة عندها ذهب بتلبسه عليه زكاة؟").first
  end

  test "finds the nisab rule" do
    assert_equal "R1", ids("قديش النصاب؟").first
  end

  test "finds the debt rules" do
    assert_equal %w[R20 R21], ids("بخصم الدين؟").first(2)
  end

  test "finds the debt forgiveness rule" do
    assert_equal "R27", ids("بقدر اسامح صاحبي بالدين واحسبه زكاة").first
  end

  test "answers in English too" do
    assert_equal "R10", ids("is jewelry zakatable").first
  end

  test "returns nothing for an empty or unrelated question" do
    assert_empty ids("")
    assert_empty ids("weather tomorrow")
  end

  test "every keyword list points at an existing rule" do
    Zakat::RuleSearch.keywords.each_key { |id| assert Zakat::Rules.exists?(id), id }
  end
end
