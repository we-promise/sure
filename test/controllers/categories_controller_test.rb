require "test_helper"

class CategoriesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @family = @user.family
    @transaction = transactions :one
    ensure_tailwind_build
  end

  test "index" do
    get categories_url
    assert_response :success
    assert_select "#category_#{categories(:food_and_drink).id} > [data-testid='category-content']", count: 1
    assert_select "#category_#{categories(:food_and_drink).id} > [data-testid='category-actions']", count: 1
    assert_select "#category_#{categories(:food_and_drink).id} [data-testid='category-name']", text: categories(:food_and_drink).name
  end

  test "index indents categories by hierarchy depth" do
    housing = @family.categories.create!(name: "Indent Housing", color: "#000000", lucide_icon: "folder")
    utilities = @family.categories.create!(name: "Indent Utilities", color: "#000000", lucide_icon: "folder", parent: housing)
    electricity = @family.categories.create!(name: "Indent Electricity", color: "#000000", lucide_icon: "folder", parent: utilities)

    get categories_url

    assert_response :success
    assert_select "#category_#{utilities.id} [data-testid='category-content'] > span.ml-2"
    assert_select "#category_#{electricity.id} [data-testid='category-content'] > span.ml-4"
  end

  test "index displays descendants immediately beneath their parent" do
    housing = @family.categories.create!(name: "Order Housing", color: "#000000", lucide_icon: "folder")
    utilities = @family.categories.create!(name: "Order Utilities", color: "#000000", lucide_icon: "folder", parent: housing)
    electricity = @family.categories.create!(name: "Order Electricity", color: "#000000", lucide_icon: "folder", parent: utilities)
    heating = @family.categories.create!(name: "Order Heating", color: "#000000", lucide_icon: "folder", parent: utilities)
    water = @family.categories.create!(name: "Order Water", color: "#000000", lucide_icon: "folder", parent: utilities)
    meter = @family.categories.create!(name: "Order Meter", color: "#000000", lucide_icon: "folder", parent: electricity)

    get categories_url

    assert_response :success
    names = Nokogiri::HTML(response.body).css("[data-testid='category-name']").map { |node| node.text.strip }
    expected = [ housing, utilities, electricity, meter, heating, water ].map(&:name)

    assert_equal expected, names.select { |name| expected.include?(name) }
  end

  test "index avoids per-category subcategory and transaction existence queries" do
    4.times do |idx|
      parent = @family.categories.create!(
        name: "Performance Parent #{idx}",
        color: "#000000",
        lucide_icon: "folder"
      )
      child = @family.categories.create!(
        name: "Performance Child #{idx}",
        color: "#111111",
        lucide_icon: "folder",
        parent: parent
      )
      transaction = Transaction.create!(category: child)
      Entry.create!(
        account: accounts(:depository),
        entryable: transaction,
        name: "Performance transaction #{idx}",
        date: Date.current,
        amount: 10,
        currency: "USD"
      )
    end

    queries = capture_sql_queries { get categories_url }

    assert_response :success
    assert_select "[data-testid='category-name']", text: "Performance Parent 0"
    assert_select "[data-testid='category-name']", text: "Performance Child 0"

    assert_empty queries.grep(/FROM "categories" WHERE "categories"\."parent_id" =/)
    assert_empty queries.grep(/FROM "transactions" WHERE "transactions"\."category_id" =/)
  end

  test "new" do
    get new_category_url
    assert_response :success
  end

  test "create" do
    color = Category::COLORS.sample

    assert_difference "Category.count", +1 do
      post categories_url, params: {
        category: {
          name: "New Category",
          color: color } }
    end

    new_category = Category.order(:created_at).last

    assert_redirected_to categories_url
    assert_equal "New Category", new_category.name
    assert_equal color, new_category.color
  end

  test "create fails if name is not unique" do
    assert_no_difference "Category.count" do
      post categories_url, params: {
        category: {
          name: categories(:food_and_drink).name,
          color: Category::COLORS.sample } }
    end

    assert_response :unprocessable_entity
  end

  test "create as json returns rendered category option" do
    color = Category::COLORS.sample

    assert_difference "Category.count", +1 do
      post categories_url(format: :json), params: {
        category: {
          name: "JSON Category",
          color: color } }
    end

    assert_response :created

    response_json = JSON.parse(response.body)
    new_category = Category.find(response_json.fetch("id"))

    assert_equal "JSON Category", response_json.fetch("name")
    assert_equal color, response_json.fetch("color")
    assert_equal "JSON Category", new_category.name
    assert_includes response_json.fetch("html"), "JSON Category"
    assert_includes response_json.fetch("html"), new_category.id
  end

  test "create as json returns errors for invalid category" do
    assert_no_difference "Category.count" do
      post categories_url(format: :json), params: {
        category: {
          name: categories(:food_and_drink).name,
          color: Category::COLORS.sample } }
    end

    assert_response :unprocessable_entity

    response_json = JSON.parse(response.body)
    assert response_json.fetch("errors").any?
  end

  test "create as json with a parent makes a subcategory" do
    parent = categories(:food_and_drink)

    assert_difference "Category.count", +1 do
      post categories_url(format: :json), params: {
        category: { name: "JSON Subcategory", color: Category::COLORS.first, parent_id: parent.id } }
    end

    assert_response :created
    new_category = Category.find(JSON.parse(response.body).fetch("id"))
    assert_equal parent, new_category.parent
    assert_includes JSON.parse(response.body).fetch("html"), "category-select-subcategory-indicator"
  end

  test "create as json rejects a parent from another family" do
    foreign_parent = families(:empty).categories.create!(name: "Foreign Parent", color: "#123456")

    assert_no_difference "Category.count" do
      post categories_url(format: :json), params: {
        category: { name: "Sneaky Child", color: Category::COLORS.first, parent_id: foreign_parent.id } }
    end

    assert_response :unprocessable_entity
    # The inline create reads `errors` first (then `error`, then `message`).
    assert_includes JSON.parse(response.body).fetch("errors"), "Parent is invalid"
  end

  test "create and assign to transaction" do
    color = Category::COLORS.sample

    assert_difference "Category.count", +1 do
      post categories_url, params: {
        transaction_id: @transaction.id,
        category: {
          name: "New Category",
          color: color } }
    end

    new_category = Category.order(:created_at).last

    assert_redirected_to categories_url
    assert_equal "New Category", new_category.name
    assert_equal color, new_category.color
    assert_equal @transaction.reload.category, new_category
  end

  test "edit" do
    get edit_category_url(categories(:food_and_drink))
    assert_response :success
  end

  test "update" do
    new_color = Category::COLORS.without(categories(:income).color).sample

    assert_changes -> { categories(:income).name }, to: "New Name" do
      assert_changes -> { categories(:income).reload.color }, to: new_color do
        patch category_url(categories(:income)), params: {
          category: {
            name: "New Name",
            color: new_color } }
      end
    end

    assert_redirected_to categories_url
  end

  test "guest cannot create category" do
    sign_in family_guest

    assert_no_difference "Category.count" do
      post categories_url, params: {
        category: {
          name: "Guest Category",
          color: Category::COLORS.sample } }
    end

    assert_redirected_to accounts_url
  end

  test "guest cannot destroy category" do
    sign_in family_guest

    assert_no_difference "Category.count" do
      delete category_url(categories(:food_and_drink))
    end

    assert_redirected_to accounts_url
  end

  test "member can create category" do
    sign_in users(:family_member)

    assert_difference "Category.count", 1 do
      post categories_url, params: {
        category: {
          name: "Member Category",
          color: Category::COLORS.sample } }
    end

    assert_redirected_to categories_url
  end

  test "bootstrap" do
    # 22 default categories minus 2 that already exist in fixtures (Income, Food & Drink)
    assert_difference "Category.count", 20 do
      post bootstrap_categories_url
    end

    assert_redirected_to categories_url
  end

  test "merge renders in the settings layout" do
    get merge_categories_path

    assert_response :success
    assert_select "#mobile-settings-nav"
    assert_select "form[action='#{perform_merge_categories_path}'] button[type='submit']"
  end

  test "merge renders without the settings layout for modal frame requests" do
    get merge_categories_path, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_no_match(/<html/i, response.body)
    assert_no_match(/<turbo-frame id="modal"><\/turbo-frame>/, response.body)
    assert_select "dialog"
  end

  test "merge orders subcategories immediately after their parent" do
    parent = @family.categories.create!(
      name: "Zoo",
      color: "#000000",
      lucide_icon: "folder"
    )
    child = @family.categories.create!(
      name: "Apple",
      color: "#111111",
      lucide_icon: "folder",
      parent: parent
    )

    get merge_categories_path

    assert_response :success

    form = Nokogiri::HTML(response.body).at_css("form[action='#{perform_merge_categories_path}']")
    assert_not_nil form

    category_ids = form.css("[data-select-target='option']").map { |option| option["data-value"] }
    source_ids = form.css("input[name='source_ids[]']").map { |input| input["value"] }
    parent_index = category_ids.index(parent.id)
    child_index = category_ids.index(child.id)

    assert_not_nil parent_index
    assert_not_nil child_index
    assert_equal parent_index + 1, child_index
    assert_equal category_ids, source_ids
  end

  test "merge selected categories into an existing category" do
    target = @family.categories.create!(
      name: "Dining",
      color: "#111111",
      lucide_icon: "utensils"
    )
    source = @family.categories.create!(
      name: "Coffee Shops",
      color: "#000000",
      lucide_icon: "coffee"
    )
    transaction = Transaction.create!(category: source)
    Entry.create!(
      account: accounts(:depository),
      entryable: transaction,
      name: "Coffee transaction",
      date: Date.current,
      amount: 10,
      currency: "USD"
    )

    assert_difference "Category.count", -1 do
      post perform_merge_categories_path, params: {
        target_id: target.id,
        source_ids: [ source.id ]
      }
    end

    assert_redirected_to categories_path
    assert_equal target, transaction.reload.category
    assert_not Category.exists?(source.id)
  end

  test "merge redirects when a source category cannot be destroyed" do
    target = @family.categories.create!(
      name: "Destroy Failure Target",
      color: "#000000",
      lucide_icon: "shapes"
    )
    source = @family.categories.create!(
      name: "Destroy Failure Source",
      color: "#111111",
      lucide_icon: "shapes"
    )

    Category::Merger.any_instance
                    .stubs(:merge!)
                    .raises(ActiveRecord::RecordNotDestroyed.new("cannot destroy category", source))

    post perform_merge_categories_path, params: {
      target_id: target.id,
      source_ids: [ source.id ]
    }

    assert_redirected_to merge_categories_path
    assert Category.exists?(source.id)
  end

  test "merge rejects selecting the target as a source" do
    target = @family.categories.create!(
      name: "Self Target",
      color: "#000000",
      lucide_icon: "shapes"
    )
    source = @family.categories.create!(
      name: "Self Source",
      color: "#111111",
      lucide_icon: "shapes"
    )

    post perform_merge_categories_path, params: {
      target_id: target.id,
      source_ids: [ target.id, source.id ]
    }

    assert_redirected_to merge_categories_path
    assert Category.exists?(target.id)
    assert Category.exists?(source.id)
  end

  test "merge rejects parent category into any descendant" do
    parent = @family.categories.create!(
      name: "Parent Category",
      color: "#000000",
      lucide_icon: "folder"
    )
    child = @family.categories.create!(
      name: "Child Category",
      color: "#111111",
      lucide_icon: "folder",
      parent: parent
    )
    grandchild = @family.categories.create!(
      name: "Grandchild Category",
      color: "#222222",
      lucide_icon: "folder"
    )
    # Category validation normally prevents this depth; the merger still guards
    # against stale or imported data with deeper hierarchies.
    grandchild.update_column(:parent_id, child.id)

    post perform_merge_categories_path, params: {
      target_id: grandchild.id,
      source_ids: [ parent.id ]
    }

    assert_redirected_to merge_categories_path
    assert Category.exists?(parent.id)
  end

  test "merge reparents source children to target category" do
    target = @family.categories.create!(
      name: "Target Category",
      color: "#000000",
      lucide_icon: "folder"
    )
    source = @family.categories.create!(
      name: "Source Category",
      color: "#111111",
      lucide_icon: "folder"
    )
    child = @family.categories.create!(
      name: "Source Child Category",
      color: "#222222",
      lucide_icon: "folder",
      parent: source
    )

    post perform_merge_categories_path, params: {
      target_id: target.id,
      source_ids: [ source.id ]
    }

    assert_redirected_to categories_path
    assert_equal target.id, child.reload.parent_id
    assert_not Category.exists?(source.id)
  end

  test "merge rejects moving source children under a subcategory target" do
    parent = @family.categories.create!(
      name: "Target Parent Category",
      color: "#000000",
      lucide_icon: "folder"
    )
    target = @family.categories.create!(
      name: "Target Subcategory",
      color: "#111111",
      lucide_icon: "folder",
      parent: parent
    )
    source = @family.categories.create!(
      name: "Source With Child",
      color: "#222222",
      lucide_icon: "folder"
    )
    child = @family.categories.create!(
      name: "Source Child",
      color: "#333333",
      lucide_icon: "folder",
      parent: source
    )

    post perform_merge_categories_path, params: {
      target_id: target.id,
      source_ids: [ source.id ]
    }

    assert_redirected_to merge_categories_path
    assert Category.exists?(source.id)
    assert_equal source.id, child.reload.parent_id
  end

  test "merge ignores categories outside current family" do
    other = families(:empty).categories.create!(
      name: "Other Family Category",
      color: "#000000",
      lucide_icon: "shapes"
    )

    post perform_merge_categories_path, params: {
      target_id: categories(:income).id,
      source_ids: [ other.id ]
    }

    assert_redirected_to merge_categories_path
    assert Category.exists?(other.id)
  end

  test "new renders a locked dialog when categories are locked" do
    @family.update!(categories_locked: true)

    get new_category_url

    assert_response :success
    assert_select "turbo-frame#modal dialog"
    assert_match I18n.t("categories.index.locked_message"), response.body
  end

  test "create is blocked when categories are locked" do
    @family.update!(categories_locked: true)

    assert_no_difference "Category.count" do
      post categories_url, params: {
        category: { name: "Locked Out", color: Category::COLORS.sample } }
    end

    assert_redirected_to categories_url
  end

  test "create as json reports the locked error" do
    @family.update!(categories_locked: true)

    assert_no_difference "Category.count" do
      post categories_url(format: :json), params: {
        category: { name: "Locked Out", color: Category::COLORS.sample } }
    end

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body).fetch("errors"), I18n.t("categories.locked")
  end

  test "create as json shows members the lock explanation without the unlock instruction" do
    @family.update!(categories_locked: true)
    sign_in users(:family_member)

    assert_no_difference "Category.count" do
      post categories_url(format: :json), params: {
        category: { name: "Locked Out", color: Category::COLORS.sample } }
    end

    assert_response :unprocessable_entity
    errors = JSON.parse(response.body).fetch("errors")
    assert_includes errors, I18n.t("categories.index.locked_message")
    assert_not_includes errors, I18n.t("categories.locked")
  end

  test "bootstrap is blocked when categories are locked" do
    @family.update!(categories_locked: true)

    assert_no_difference "Category.count" do
      post bootstrap_categories_url
    end

    assert_redirected_to categories_url
  end

  test "admin can lock and unlock categories" do
    assert_not @family.categories_locked?

    patch toggle_lock_categories_url(locked: true)

    assert_redirected_to categories_url
    assert @family.reload.categories_locked?

    patch toggle_lock_categories_url(locked: false)

    assert_not @family.reload.categories_locked?
  end

  test "locking twice keeps categories locked" do
    patch toggle_lock_categories_url(locked: true)
    patch toggle_lock_categories_url(locked: true)

    assert @family.reload.categories_locked?
  end

  test "toggle_lock accepts a JSON boolean locked value" do
    patch toggle_lock_categories_url, params: { locked: true }, as: :json

    assert @family.reload.categories_locked?
  end

  test "toggle_lock rejects a non-boolean locked value" do
    patch toggle_lock_categories_url, params: { locked: "banana" }

    assert_response :bad_request
    assert_not @family.reload.categories_locked?
  end

  test "non-admin cannot toggle the category lock" do
    sign_in users(:family_member)

    patch toggle_lock_categories_url(locked: true)

    assert_redirected_to accounts_url
    assert_not @family.reload.categories_locked?
  end

  test "create does not categorize a transaction on an account the member cannot annotate" do
    member = users(:family_member)
    private_account = @family.accounts.create!(name: "Admin Private Checking", owner: @user, balance: 0,
                                               currency: "USD", accountable: Depository.new)
    private_entry = private_account.entries.create!(name: "Private", date: Date.current, amount: 10,
                                                    currency: "USD", entryable: Transaction.new)
    read_only_entry = accounts(:credit_card).entries.create!(name: "Read only", date: Date.current, amount: 10,
                                                             currency: "USD", entryable: Transaction.new)
    sign_in member

    [ private_entry, read_only_entry ].each do |entry|
      assert_no_difference "Category.count" do
        post categories_url, params: { transaction_id: entry.transaction.id, category: { name: "Leak #{entry.id}", color: "#000000" } }
      end
      assert_response :not_found
      assert_nil entry.transaction.reload.category
    end
  end

  test "create categorizes a transaction on an account shared with the member at the annotate tier" do
    member = users(:family_member)
    shared_account = @family.accounts.create!(name: "Admin Annotate Checking", owner: @user, balance: 0,
                                              currency: "USD", accountable: Depository.new)
    shared_account.account_shares.create!(user: member, permission: "read_write", include_in_finances: true)
    shared_entry = shared_account.entries.create!(name: "Shared", date: Date.current, amount: 10,
                                                  currency: "USD", entryable: Transaction.new)
    sign_in member

    post categories_url, params: { transaction_id: shared_entry.transaction.id, category: { name: "Shared Category", color: "#000000" } }

    assert_equal "Shared Category", shared_entry.transaction.reload.category&.name
  end

  private
    def capture_sql_queries
      queries = []
      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        next if payload[:cached]
        next if %w[SCHEMA TRANSACTION].include?(payload[:name])

        queries << payload[:sql].squish
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        yield
      end

      queries
    end
end
