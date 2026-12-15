require "test_helper"

class BayesCategorizeJobTest < ActiveJob::TestCase
  setup do
    @family = families(:empty)
  end

  test "Run fills merchants, then categories from merchants, while their rules are on, then runs Bayes" do
    @family.stubs(:classifier_rule_active?).with("fill_similar_merchants").returns(true)
    @family.stubs(:classifier_rule_active?).with("fill_merchant_category").returns(true)
    sequence = sequence("run")
    @family.expects(:fill_similar_merchants).in_sequence(sequence)
    @family.expects(:fill_merchant_categories).in_sequence(sequence)
    @family.expects(:bayes_categorize_uncategorized).in_sequence(sequence)

    BayesCategorizeJob.perform_now(@family)
  end

  test "Run skips the matcher and the merchant category fill while their rules are off" do
    @family.stubs(:classifier_rule_active?).with("fill_similar_merchants").returns(false)
    @family.stubs(:classifier_rule_active?).with("fill_merchant_category").returns(false)
    @family.expects(:fill_similar_merchants).never
    @family.expects(:fill_merchant_categories).never
    @family.expects(:bayes_categorize_uncategorized)

    BayesCategorizeJob.perform_now(@family)
  end
end
