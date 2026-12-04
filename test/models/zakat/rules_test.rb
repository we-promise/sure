require "test_helper"

class Zakat::RulesTest < ActiveSupport::TestCase
  test "nisab weights are 85 g of gold and 595 g of silver" do
    assert_equal 85, Zakat::Rules.nisab_grams(:gold)
    assert_equal 595, Zakat::Rules.nisab_grams("silver")
  end

  test "unknown metal is rejected" do
    assert_raises(ArgumentError) { Zakat::Rules.nisab_grams(:platinum) }
  end

  test "lunar rate is one fortieth" do
    assert_equal BigDecimal("0.025"), Zakat::Rules.rate_for(:lunar)
  end

  test "solar rate is scaled for the longer year to about 2.577 percent" do
    rate = Zakat::Rules.rate_for(:solar)

    assert_equal BigDecimal("0.0258"), rate.round(4)
    assert_equal BigDecimal("2.577"), (rate * 100).round(3)
  end

  test "unknown calendar is rejected" do
    assert_raises(ArgumentError) { Zakat::Rules.rate_for(:julian) }
  end

  test "every rule key points to a section that exists in RULES.md" do
    headings = Rails.root.join(Zakat::Rules::RULES_DOC_PATH).read.scan(/^### (.+)$/).flatten
    anchors = headings.map { |heading| github_anchor(heading) }

    Zakat::Rules::RULE_SECTIONS.each do |key, section|
      assert_includes anchors, section[:anchor], "#{key} points to a missing RULES.md section"
      assert_equal "#{Zakat::Rules::RULES_DOC_PATH}##{section[:anchor]}", Zakat::Rules.rule_path(key)
    end
  end

  test "rule ids follow the RULES.md numbering" do
    assert_equal "R1a", Zakat::Rules.rule_id(:nisab)
    assert_equal "R10", Zakat::Rules.rule_id(:debts)
  end

  private
    def github_anchor(heading)
      heading.downcase.gsub(/[^\p{Alnum}\s-]/, "").strip.gsub(/\s/, "-")
    end
end
