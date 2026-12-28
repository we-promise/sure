require "test_helper"

class Entry::SplitRuleSuggestionTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @entry = create_transaction(amount: 400, name: "PG&E", account: accounts(:depository))
  end

  test "keeps a part's family merchant" do
    merchant = merchants(:netflix)

    assert_includes suggestion_with(merchant), merchant.id
  end

  test "is withheld when a rule couldn't keep a part's provider merchant" do
    assert_nil suggestion_with(ProviderMerchant.create!(name: "Bank's Utility Co", source: "plaid"))
  end

  private
    def suggestion_with(merchant)
      @entry.split!([ { name: "Mine", amount: 100, merchant_id: merchant.id }, { name: "Rest", amount: 300 } ])
      Entry::SplitRuleSuggestion.new(@entry).action_value
    end
end
