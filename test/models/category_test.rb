require "test_helper"

class CategoryTest < ActiveSupport::TestCase
  def setup
    @family = families(:dylan_family)
  end

  test "replacing and destroying" do
    transactions = categories(:food_and_drink).transactions.to_a

    categories(:food_and_drink).replace_and_destroy!(categories(:income))

    assert_equal categories(:income), transactions.map { |t| t.reload.category }.uniq.first
  end

  test "replacing with nil should nullify the category" do
    transactions = categories(:food_and_drink).transactions.to_a

    categories(:food_and_drink).replace_and_destroy!(nil)

    assert_nil transactions.map { |t| t.reload.category }.uniq.first
  end

  test "replacing and destroying invalidates entries_cache_version" do
    before = @family.entries_cache_version

    travel 1.second do
      categories(:food_and_drink).replace_and_destroy!(categories(:income))
    end

    assert_not_equal before, @family.entries_cache_version
  end

  test "replacing with nil invalidates entries_cache_version" do
    before = @family.entries_cache_version

    travel 1.second do
      categories(:food_and_drink).replace_and_destroy!(nil)
    end

    assert_not_equal before, @family.entries_cache_version
  end

  test "destroy nullifies transaction categories and bumps entries_cache_version" do
    transaction = transactions(:one)
    before = @family.entries_cache_version

    travel 1.second do
      categories(:food_and_drink).destroy!
    end

    assert_nil transaction.reload.category_id
    assert_not_equal before, @family.entries_cache_version
  end

  test "destroying parent category preserves subcategory transaction assignments" do
    parent = @family.categories.create!(
      name: "Parent With Child Transactions",
      color: "#000000",
      lucide_icon: "folder"
    )
    subcategory = @family.categories.create!(
      name: "Child With Transactions",
      color: "#111111",
      lucide_icon: "folder",
      parent: parent
    )
    transaction = Transaction.create!(category: subcategory)

    assert_difference "Category.count", -1 do
      parent.destroy!
    end

    assert_nil subcategory.reload.parent_id
    assert_equal subcategory, transaction.reload.category
  end

  test "invalid parent_id does not raise during validation" do
    category = Category.new(
      name: "Orphan Subcategory",
      color: "#000000",
      lucide_icon: "folder",
      family: @family,
      parent_id: SecureRandom.uuid
    )

    assert_nothing_raised { category.valid? }
    assert_not category.subcategory?
    assert_nil category.parent
  end

  test "a parent must belong to the same family" do
    other_family = families(:empty)
    foreign_parent = other_family.categories.create!(name: "Foreign Parent", color: "#123456")

    category = @family.categories.new(name: "Cross Family Child", color: "#000000", parent: foreign_parent)

    assert_not category.valid?
    assert category.errors.of_kind?(:parent, :invalid)
  end

  test "a parent from the same family is accepted" do
    parent = categories(:food_and_drink)
    category = @family.categories.create!(name: "Same Family Child", color: "#000000", parent: parent)

    assert_equal parent, category.parent
    assert_equal parent.color, category.color, "subcategories inherit their parent's color"
  end

  test "changing a parent's color updates its subcategories" do
    parent = categories(:food_and_drink)
    subcategory = @family.categories.create!(name: "Color Child", color: "#000000", parent: parent)
    previous_updated_at = subcategory.updated_at

    travel 1.second do
      parent.update!(color: "#123456")
    end

    subcategory.reload
    assert_equal "#123456", subcategory.color
    assert_operator subcategory.updated_at, :>, previous_updated_at
  end

  test "allows unlimited nesting depth" do
    # Verify 4-level deep hierarchy works (was previously limited to 2 levels)
    assert_equal 0, categories(:level_1).depth
    assert_nil categories(:level_1).parent

    assert_equal 1, categories(:level_2).depth
    assert_equal categories(:level_1), categories(:level_2).parent

    assert_equal 2, categories(:level_3).depth
    assert_equal categories(:level_2), categories(:level_3).parent
    assert_equal categories(:level_1), categories(:level_3).root

    assert_equal 3, categories(:level_4).depth
    assert_equal categories(:level_3), categories(:level_4).parent
    assert_equal categories(:level_1), categories(:level_4).root
  end

  test "rejects reparenting a category under one of its descendants" do
    root = @family.categories.create!(name: "Cycle Root", color: "#123456")
    child = @family.categories.create!(name: "Cycle Child", color: "#123456", parent: root)
    grandchild = @family.categories.create!(name: "Cycle Grandchild", color: "#123456", parent: child)

    root.parent = grandchild

    assert_not root.valid?
    assert_not_empty root.errors[:parent]
  end

  test "replacement reparenting updates the entire descendant tree" do
    root = @family.categories.create!(name: "Replace Root", color: "#123456")
    child = @family.categories.create!(name: "Replace Child", color: "#123456", parent: root)
    grandchild = @family.categories.create!(name: "Replace Grandchild", color: "#123456", parent: child)
    replacement = @family.categories.create!(name: "Replacement", color: "#654321")

    root.replace_and_destroy!(replacement)

    assert_equal replacement.id, child.reload.parent_id
    assert_equal child.id, grandchild.reload.parent_id
    assert_equal replacement.id, grandchild.root.id
  end

  test "all_investment_contributions_names returns all locale variants" do
    names = Category.all_investment_contributions_names

    assert_includes names, "Investment Contributions"  # English
    assert_includes names, "Contributions aux investissements"  # French
    assert_includes names, "Investeringsbijdragen"  # Dutch
    assert names.all? { |name| name.is_a?(String) }
    assert_equal names, names.uniq  # No duplicates
  end

  test "display_name localizes default category names" do
    I18n.with_locale(:"zh-CN") do
      assert_equal "餐饮", categories(:food_and_drink).display_name
      assert_equal "未分类", Category.uncategorized.display_name
    end
  end

  test "display_name returns default category names in english" do
    I18n.with_locale(:en) do
      assert_equal "Food & Drink", categories(:food_and_drink).display_name
      assert_equal "Uncategorized", Category.uncategorized.display_name
    end
  end

  test "rejects the reserved Uncategorized filter sentinel as a name" do
    category = Category.new(name: Category::UNCATEGORIZED_FILTER_VALUE, color: "#123456", lucide_icon: "folder", family: @family)

    assert_not category.valid?
    assert_includes category.errors[:name], "is reserved"
  end

  test "filter_value returns the sentinel for the synthetic Uncategorized category and the name for real categories" do
    assert_equal Category::UNCATEGORIZED_FILTER_VALUE, Category.uncategorized.filter_value
    assert_equal categories(:food_and_drink).name, categories(:food_and_drink).filter_value
  end

  test "filter_value stays the sentinel even when read under a different locale than it was built in" do
    # Regression test: filter_value must not rely on a locale-sensitive name
    # comparison (uncategorized? checks name against I18n.t in the *current*
    # locale), or a synthetic instance built under one locale and read under
    # another would silently stop matching.
    synthetic = I18n.with_locale(:"zh-CN") { Category.uncategorized }

    I18n.with_locale(:en) do
      assert_equal Category::UNCATEGORIZED_FILTER_VALUE, synthetic.filter_value
    end
  end

  test "display_name preserves custom category names" do
    category = Category.new(name: "School Supplies", color: "#123456", lucide_icon: "book", family: @family)

    I18n.with_locale(:"zh-CN") do
      assert_equal "School Supplies", category.display_name
    end
  end

  test "display_name_with_parent localizes default parent and child names" do
    category = Category.new(
      name: "Groceries",
      color: "#123456",
      lucide_icon: "shopping-bag",
      family: @family,
      parent: categories(:food_and_drink)
    )

    I18n.with_locale(:"zh-CN") do
      assert_equal "餐饮 > 杂货", category.display_name_with_parent
    end
  end

  test "display_name_with_parent preserves custom child names" do
    category = Category.new(
      name: "Coffee Beans",
      color: "#123456",
      lucide_icon: "coffee",
      family: @family,
      parent: categories(:food_and_drink)
    )

    I18n.with_locale(:"zh-CN") do
      assert_equal "餐饮 > Coffee Beans", category.display_name_with_parent
    end
  end

  test "name_with_parent includes every ancestor" do
    housing = @family.categories.create!(name: "Path Housing", color: "#123456")
    utilities = @family.categories.create!(name: "Path Utilities", parent: housing, color: "#123456")
    electricity = @family.categories.create!(name: "Path Electricity", parent: utilities, color: "#123456")
    meter = @family.categories.create!(name: "Path Meter", parent: electricity, color: "#123456")

    assert_equal "Path Housing > Path Utilities > Path Electricity > Path Meter", meter.name_with_parent
  end

  test "should accept valid 6-digit hex colors" do
    [ "#FFFFFF", "#000000", "#123456", "#ABCDEF", "#abcdef" ].each do |color|
      category = Category.new(name: "Category #{color}", color: color, lucide_icon: "shapes", family: @family)
      assert category.valid?, "#{color} should be valid"
    end
  end

  test "should reject invalid colors" do
    [ "invalid", "#123", "#1234567", "#GGGGGG", "red", "ffffff", "#ffff", "" ].each do |color|
      category = Category.new(name: "Category #{color}", color: color, lucide_icon: "shapes", family: @family)
      assert_not category.valid?, "#{color} should be invalid"
      assert_includes category.errors[:color], "is invalid"
    end
  end

  test "ids_with_transactions returns a lookup hash for categorized transactions" do
    category = categories(:food_and_drink)
    transaction = Transaction.create!(category: category)
    Entry.create!(
      account: accounts(:depository),
      entryable: transaction,
      name: "Lookup transaction",
      date: Date.current,
      amount: 10,
      currency: "USD"
    )

    lookup = Category.ids_with_transactions(family: @family, category_ids: [ category.id, 0 ])

    assert lookup.key?(category.id)
    assert_not lookup.key?(0)
  end

  test "alphabetically_by_hierarchy orders a category's subcategories immediately after it" do
    ordered = @family.categories.alphabetically_by_hierarchy.to_a

    parent_index = ordered.index(categories(:food_and_drink))
    child_index = ordered.index(categories(:subcategory))

    assert_not_nil parent_index
    assert_not_nil child_index
    assert_equal parent_index + 1, child_index
  end

  test "recently_used_for orders by last_used_at, most recent first" do
    older = categories(:income)
    newer = categories(:food_and_drink)
    older.update!(last_used_at: 2.days.ago)
    newer.update!(last_used_at: 1.day.ago)

    assert_equal [ newer, older ], Category.recently_used_for(family: @family).to_a
  end

  test "recently_used_for excludes categories with no usage yet" do
    categories(:food_and_drink).update!(last_used_at: 1.day.ago)

    assert_not_includes Category.recently_used_for(family: @family).to_a, categories(:income)
  end

  test "recently_used_for excludes given categories and respects limit" do
    a = categories(:income)
    b = categories(:food_and_drink)
    c = categories(:subcategory)
    a.update!(last_used_at: 3.days.ago)
    b.update!(last_used_at: 2.days.ago)
    c.update!(last_used_at: 1.day.ago)

    result = Category.recently_used_for(family: @family, excluding: b, limit: 1)

    assert_equal [ c ], result.to_a
  end
end
