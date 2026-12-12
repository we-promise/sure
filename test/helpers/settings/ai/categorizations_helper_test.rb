require "test_helper"

class Settings::Ai::CategorizationsHelperTest < ActionView::TestCase
  include Settings::Ai::CategorizationsHelper

  test "categorization_shadow_summary samples comparisons, agreement and named disagreements" do
    family = families(:dylan_family)
    coffee = family.categories.create!(name: "Coffee")
    groceries = family.categories.create!(name: "Groceries")
    other = families(:empty)
    other.ai_comparisons.create!(feature: "categorize", agreed: true, subject_type: "Transaction",
                                 primary_value: nil, shadow_value: nil)

    summary = categorization_shadow_summary(family)
    assert_equal 0, summary[:sampled]
    assert_nil summary[:agreement]
    assert_empty summary[:disagreements]

    3.times { family.ai_comparisons.create!(feature: "categorize", agreed: true, subject_type: "Transaction",
                                            primary_value: coffee.id, shadow_value: coffee.id) }
    disagree = family.ai_comparisons.create!(feature: "categorize", agreed: false, subject_type: "Transaction",
                                             primary_value: coffee.id, shadow_value: groceries.id)

    summary = categorization_shadow_summary(family)
    assert_equal 4, summary[:sampled], "the other family's rows are not counted"
    assert_in_delta 75.0, summary[:agreement], 0.01
    assert_equal [ disagree ], summary[:disagreements].to_a
    assert_equal "Groceries", summary[:disagreements].sole.category_name(:shadow, summary[:names])
    assert_equal "Coffee", summary[:disagreements].sole.category_name(:primary, summary[:names])
  end
end
