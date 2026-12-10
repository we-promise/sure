require "test_helper"

# Ties each background feature's `sends:` in Ai::Routes to what its generation hands the provider.
# The prompts render every prompt local as JSON, so each local's fields are what leaves the box. A
# field a requester starts sending fails here until it is mapped to a declared item, and a declared
# item nothing sends fails too.
class AiProviderPayloadManifestTest < ActiveSupport::TestCase
  include EntriesTestHelper

  # What each field of each prompt local discloses. Record ids are opaque and disclose nothing.
  # Amounts go unsigned, so `classification` (income or expense) is the only direction sent.
  FIELD_ITEMS = {
    transactions: {
      id: [],
      amount: %i[transaction_amounts],
      classification: %i[transaction_types],
      description: %i[transaction_names transaction_notes],
      merchant: %i[merchant_names]
    },
    categories: { id: [], name: %i[category_names], is_subcategory: %i[category_names], parent_id: %i[category_names] },
    merchants: { id: [], name: %i[merchant_names] }
  }.freeze

  setup do
    @family = families(:dylan_family)
    @account = @family.accounts.create!(name: "Manifest", balance: 100, currency: "USD", accountable: Depository.new)
    @merchant = ProviderMerchant.create!(source: "lunchflow", name: "Corner Shop", provider_merchant_id: "lf_corner")
    @family.categories.create!(name: "Groceries")
  end

  test "categorize sends exactly what it declares, and its shadow sends the same" do
    entry = create_transaction(account: @account, name: "CORNER SHOP 123", notes: "milk for the office", merchant: @merchant)
    sent = Family::AutoCategorizer.new(@family, transaction_ids: [ entry.transaction.id ]).ai_generation.prompt_locals

    assert_description_carries_name_and_notes sent
    assert_equal declared(:categorize), items_in(sent)
    assert_nil Ai::Routes.fetch(:shadow_categorize)[:sends], "a shadow sends its primary's payload, so it declares none of its own"
  end

  test "detect_merchants sends exactly what it declares" do
    @family.merchants.create!(name: "Local Bakery")
    entry = create_transaction(account: @account, name: "CORNER SHOP 123", notes: "milk for the office")
    sent = Family::AutoMerchantDetector.new(@family, transaction_ids: [ entry.transaction.id ]).ai_generation.prompt_locals

    assert_description_carries_name_and_notes sent
    assert_equal declared(:detect_merchants), items_in(sent)
  end

  test "enhance_merchants sends exactly what it declares" do
    create_transaction(account: @account, name: "CORNER SHOP 123", merchant: @merchant)
    sent = ProviderMerchant::Enhancer.new(@family).ai_generation.prompt_locals

    assert_equal declared(:enhance_merchants), items_in(sent)
  end

  private

    def items_in(sent)
      sent.flat_map do |local, rows|
        fields = FIELD_ITEMS.fetch(local) { flunk "map the #{local} prompt local in FIELD_ITEMS" }
        assert rows.any?, "#{local} was empty, so its fields went unchecked"
        rows.flat_map(&:keys).uniq.flat_map do |field|
          fields.fetch(field) { flunk "map #{local}.#{field} to what it discloses in FIELD_ITEMS" }
        end
      end.to_set
    end

    def declared(feature) = Ai::Routes.fetch(feature).fetch(:sends).to_set

    def assert_description_carries_name_and_notes(sent)
      description = sent.fetch(:transactions).first.fetch(:description)
      assert_includes description, "CORNER SHOP 123"
      assert_includes description, "milk for the office"
    end
end
