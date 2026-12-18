require "test_helper"

# The classifiers that run in Sure itself and the AI layer don't know each other: the domain (a
# rule, Family) decides which to ask first, so either works without the other.
class AiLocalEnginesTest < ActiveSupport::TestCase
  ENGINES = {
    "Family::BayesCategorizer" => "app/models/family/bayes_categorizer.rb",
    "Family::BayesEvaluation" => "app/models/family/bayes_evaluation.rb",
    "Family::BayesSettings" => "app/models/family/bayes_settings.rb",
    "Family::SimilarMatcher" => "app/models/family/similar_matcher.rb",
    "Family::SimilarMerchantFiller" => "app/models/family/similar_merchant_filler.rb"
  }.freeze

  test "the AI layer names no local engine" do
    names = /\b(#{ENGINES.keys.map(&:demodulize).join("|")})\b/
    ai_files = Dir[Rails.root.join("app/models/ai/**/*.rb")]

    assert ai_files.any?
    assert_empty ai_files.select { File.read(_1).match?(names) }
  end

  test "no local engine names the AI layer" do
    ENGINES.each do |engine, path|
      assert engine.safe_constantize, "#{engine} is gone; update ENGINES"
      assert_no_match(/\bAi(::|\.)/, File.read(Rails.root.join(path)), path)
    end
  end
end
