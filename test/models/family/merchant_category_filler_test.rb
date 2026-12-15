require "test_helper"

class Family::MerchantCategoryFillerTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = Family.create!(name: "Merchant category family")
    @account = @family.accounts.create!(name: "Merchant category", balance: 0, currency: "USD", accountable: Depository.new)
    @shop = @family.merchants.create!(name: "Acme Apparel")
    @clothing = @family.categories.create!(name: "Clothing")
    @gifts = @family.categories.create!(name: "Gifts")
  end

  def transaction(name = "Card payment", **attributes)
    create_transaction(account: @account, name: name, **attributes).transaction
  end

  def fill(*transactions)
    Family::MerchantCategoryFiller.new(@family).fill(transactions.map(&:id))
  end

  test "gives a refund the category of the merchant's purchases, as a merchant_category enrichment" do
    2.times { transaction(merchant: @shop, category: @clothing, amount: 80) }
    refund = transaction("JANE DOE", merchant: @shop, amount: -40)

    assert_equal 1, fill(refund)
    assert_equal @clothing, refund.reload.category
    assert_equal "merchant_category", refund.data_enrichments.find_by(attribute_name: "category_id").source
  end

  test "needs two examples, at least 80% of them in one category" do
    transaction(merchant: @shop, category: @clothing)
    missing = transaction(merchant: @shop)

    assert_equal 0, fill(missing)

    3.times { transaction(merchant: @shop, category: @clothing) }
    transaction(merchant: @shop, category: @gifts)
    assert_equal 1, fill(missing), "4 of 5 is dominant"

    missing.reload.update!(category: nil)
    transaction(merchant: @shop, category: @gifts)
    assert_equal 0, fill(missing), "4 of 6 is not"
    assert_nil missing.reload.category_id
  end

  test "a tie at the top is never dominant" do
    transaction(merchant: @shop, category: @clothing)
    transaction(merchant: @shop, category: @gifts)
    missing = transaction(merchant: @shop)

    assert_equal 0, Family::MerchantCategoryFiller.new(@family, min_share: 0.5).fill([ missing.id ])
    assert_nil missing.reload.category_id
  end

  test "a category locked after selection is left alone and its enrichment untouched" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    target = transaction(merchant: @shop)
    Transaction.any_instance.stubs(:locked?).returns(true)
    Transaction.any_instance.expects(:enrich_attribute).never
    DataEnrichment.expects(:where).never

    assert_equal 0, fill(target)
  end

  test "leaves locked, categorized, excluded, transfer and merchantless transactions alone" do
    2.times { transaction(merchant: @shop, category: @clothing) }

    locked = transaction(merchant: @shop).tap { |t| t.lock_attr!(:category_id) }
    categorized = transaction(merchant: @shop, category: @clothing)
    excluded = transaction(merchant: @shop, excluded: true)
    transfer = transaction(merchant: @shop, kind: "funds_movement")
    merchantless = transaction

    assert_equal 0, fill(locked, categorized, excluded, transfer, merchantless)
    assert_nil locked.reload.category_id
    assert_equal @clothing, categorized.reload.category
  end

  test "a direct call skips excluded transactions too" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    excluded = transaction(merchant: @shop, excluded: true)

    assert_equal 0, fill(excluded)
    assert_nil excluded.reload.category_id
  end

  test "a manual change ends its claim, so changing back makes it history" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    filled = transaction(merchant: @shop)
    assert_equal 1, fill(filled)

    filled.reload.update!(category: @gifts)
    filled.reload.update!(category: @clothing)

    assert_not_includes @family.transactions.where(Transaction.category_from_sql("merchant_category")), filled
  end

  test "an entry excluded after selection is left alone" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    target = transaction(merchant: @shop)
    Entry.any_instance.stubs(:lock!).returns(Struct.new(:excluded?).new(true))

    assert_equal 0, fill(target)
    assert_nil target.reload.category_id
  end

  test "a refill restarts the grace period of its own label" do
    2.times { transaction(merchant: @shop, category: @clothing, date: 1.year.ago.to_date) }
    refilled = transaction(merchant: @shop)
    assert_equal 1, fill(refilled)

    travel 100.days do
      refilled.reload.update!(category: nil)
      assert_equal 1, fill(refilled)
      assert_includes @family.transactions.where(Transaction.category_from_sql("merchant_category", since: 1.day.ago)), refilled
    end
  end

  test "excluded and transfer transactions don't count as history" do
    transaction(merchant: @shop, category: @clothing, excluded: true)
    transaction(merchant: @shop, category: @clothing, kind: "funds_movement")
    transaction(merchant: @shop, category: @clothing)

    assert_equal 0, fill(transaction(merchant: @shop))
  end

  test "its own recent labels don't count until locked" do
    own = Array.new(2) { transaction(merchant: @shop).tap { |t| t.enrich_attribute(:category_id, @gifts.id, source: "merchant_category") } }
    missing = transaction(merchant: @shop)

    assert_equal 0, fill(missing)

    own.each { |t| t.lock_attr!(:category_id) }
    assert_equal 1, fill(missing)
    assert_equal @gifts, missing.reload.category
  end

  test "the family fills only the uncategorized transactions in scope" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    missing = transaction(merchant: @shop)
    elsewhere = transaction(merchant: @shop)

    assert_equal 1, @family.fill_merchant_categories(@family.transactions.where(id: missing.id))
    assert_equal @clothing, missing.reload.category
    assert_nil elsewhere.reload.category_id
  end
end
