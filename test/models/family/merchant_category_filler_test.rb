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

  test "a category locked after selection is left alone" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    target = transaction(merchant: @shop)
    Transaction.any_instance.stubs(:locked?).returns(true)

    assert_equal 0, fill(target)
    assert_nil target.reload.category_id
    assert_not target.data_enrichments.exists?(attribute_name: "category_id")
  end

  test "an entry excluded after selection is left alone" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    target = transaction(merchant: @shop)
    # Excluded once the filler holds the transaction's lock, before it reads the entry.
    Transaction.any_instance.stubs(:locked?).with { target.entry.update_columns(excluded: true) }.returns(false)

    assert_equal 0, fill(target)
    assert_nil target.reload.category_id
  end

  test "skips a transaction or entry deleted after its batch was loaded" do
    2.times { transaction(merchant: @shop, category: @clothing) }

    [ Transaction, Entry ].each do |deleted|
      targets = Array.new(2) { transaction(merchant: @shop) }
      # The batch is loaded by the time the first fill is written.
      delete_other = ->(*, payload) do
        next unless payload[:sql].start_with?('UPDATE "transactions"')

        other = Transaction.where(id: targets.map(&:id), category_id: nil)
        deleted == Entry ? Entry.where(entryable_type: "Transaction", entryable_id: other.select(:id)).delete_all : other.delete_all
      end

      filled = ActiveSupport::Notifications.subscribed(delete_other, "sql.active_record") { fill(*targets) }
      assert_equal 1, filled, "#{deleted} deleted"
    end
  end

  test "a category deleted after the history was read is skipped, and the rest still fill" do
    other_shop = @family.merchants.create!(name: "Other Shop")
    stale = transaction(merchant: @shop)
    fresh = transaction(merchant: other_shop)
    Family::MerchantCategoryFiller.any_instance.stubs(:dominant_categories)
      .returns({ @shop.id => SecureRandom.uuid, other_shop.id => @gifts.id })

    ActiveRecord::Base.transaction do
      assert_equal 1, fill(stale, fresh)
    end
    assert_nil stale.reload.category_id
    assert_equal @gifts, fresh.reload.category
  end

  test "learns only from its own family's history" do
    shared = ProviderMerchant.create!(name: "Shared Shop", source: "plaid")
    other = Family.create!(name: "Other family")
    other_account = other.accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Depository.new)
    other_clothing = other.categories.create!(name: "Clothing")
    2.times { create_transaction(account: other_account, name: "Card payment", merchant: shared, category: other_clothing) }
    missing = transaction(merchant: shared)

    assert_equal 0, fill(missing)

    2.times { transaction(merchant: shared, category: @gifts) }
    assert_equal 1, fill(missing)
    assert_equal @gifts, missing.reload.category
  end

  test "its fill shows as automatic provenance and in the AI status filter" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    filled = transaction(merchant: @shop)
    fill(filled)

    provenance = Transaction::CategoryProvenance.for(filled.reload)
    assert_equal "merchant_category", provenance.source
    assert provenance.current?
    assert_includes Transaction::Search.new(@family, filters: { ai_status: [ "current" ] }).transactions_scope.pluck(:id), filled.id
  end

  test "its own label counts as history once the grace period is over" do
    2.times { transaction(merchant: @shop).tap { |t| t.enrich_attribute(:category_id, @clothing.id, source: "merchant_category") } }
    missing = transaction(merchant: @shop)

    assert_equal 0, fill(missing)

    travel 91.days do
      assert_equal 1, fill(missing)
      assert_equal @clothing, missing.reload.category
    end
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
