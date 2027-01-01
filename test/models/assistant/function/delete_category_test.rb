require "test_helper"

class Assistant::Function::DeleteCategoryTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include PreviewTokenTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @category = categories(:food_and_drink)
    @fn = Assistant::Function::DeleteCategory.new(@user)
    @preview = Assistant::Function::PreviewDeleteCategory.new(@user)
  end

  test "preview_delete_category shows the deletion, issues a token and writes nothing" do
    transaction = transactions(:one)
    replacement = categories(:income)

    result = assert_no_difference [ "Category.count", "BudgetCategory.count" ] do
      @preview.call("id" => @category.id, "replacement_id" => replacement.id)
    end

    assert_equal true, result[:success]
    assert_not result.key?(:deleted)
    assert_equal @category.name, result[:preview][:category][:name]
    assert_equal @category.transactions.count, result[:preview][:transaction_count]
    assert_equal replacement.name, result[:preview][:replacement][:name]
    assert_includes result[:preview][:subcategories], categories(:subcategory).name
    assert result[:preview_token].present?
    assert_equal @category, transaction.reload.category
    assert_equal categories(:subcategory).parent_id, @category.id
  end

  test "without a preview_token it deletes nothing and points to preview_delete_category" do
    result = @fn.call("id" => @category.id)

    assert_equal false, result[:success]
    assert_equal "preview_required", result[:error]
    assert_equal "preview_delete_category", result[:preview_tool]
    assert_includes result[:message], "preview_delete_category"
    assert Category.exists?(@category.id)
    assert_equal @category, transactions(:one).reload.category
  end

  test "deletes category and uncategorizes its transactions with the token from its preview" do
    transaction = transactions(:one)
    assert_equal @category, transaction.category

    result = delete_with_preview("id" => @category.id)

    assert result[:success]
    assert result[:deleted]
    assert_not Category.exists?(@category.id)
    assert_nil transaction.reload.category_id
  end

  test "moves transactions to the replacement category" do
    transaction = transactions(:one)
    replacement = categories(:income)

    result = delete_with_preview("id" => @category.id, "replacement_id" => replacement.id)

    assert result[:success]
    assert_equal replacement.id, result[:replacement_id]
    assert_equal replacement, transaction.reload.category
  end

  test "promotes subcategories of a deleted parent to top-level" do
    sub = categories(:subcategory)

    delete_with_preview("id" => @category.id)

    assert_nil sub.reload.parent_id
  end

  test "refuses a token previewed for another replacement" do
    token = @preview.call("id" => @category.id)[:preview_token]

    result = @fn.call("id" => @category.id, "replacement_id" => categories(:income).id, "preview_token" => token)

    assert_equal "preview_stale", result[:error]
    assert_equal categories(:income).name, result[:preview][:replacement][:name]
    assert Category.exists?(@category.id)
  end

  test "refuses a token once the category gained transactions, and returns a fresh preview" do
    token = @preview.call("id" => @category.id)[:preview_token]
    create_transaction(name: "Late arrival", category: @category)

    result = @fn.call("id" => @category.id, "preview_token" => token)

    assert_equal "preview_stale", result[:error]
    assert_equal @category.transactions.count, result[:preview][:transaction_count]
    assert Category.exists?(@category.id)
  end

  test "refuses a token once the category gained transactions after the token was checked" do
    token = @preview.call("id" => @category.id)[:preview_token]
    change_after_token_check(@fn) { create_transaction(name: "Late arrival", category: @category) }

    result = @fn.call("id" => @category.id, "preview_token" => token)

    assert_equal "preview_stale", result[:error]
    assert Category.exists?(@category.id)
  end

  test "previews the recurring bills it leaves uncategorized, and a bill added since refuses the token" do
    recurring_transactions(:netflix_subscription).update!(category: @category)
    token = @preview.call("id" => @category.id, "replacement_id" => categories(:income).id).then do |result|
      assert_equal [ recurring_transactions(:netflix_subscription).id ], result[:preview][:uncategorized_bills].map { |bill| bill[:id] }
      result[:preview_token]
    end

    recurring_transactions(:inactive_subscription).update!(category: @category)
    result = @fn.call("id" => @category.id, "replacement_id" => categories(:income).id, "preview_token" => token)

    assert_equal "preview_stale", result[:error]
    assert_equal 2, result[:preview][:uncategorized_bills].size
    assert Category.exists?(@category.id)
  end

  test "names only the bills in accounts the user can open, and counts them all" do
    hidden = @family.accounts.create!(name: "Hidden Savings", balance: 0, currency: "USD", accountable: Depository.new, owner: @user)
    recurring_transactions(:netflix_subscription).update!(category: @category)
    @family.recurring_transactions.create!(
      account: hidden, name: "Secret rent", category: @category, amount: 900, currency: "USD",
      expected_day_of_month: 1, status: "active", occurrence_count: 3,
      last_occurrence_date: 1.month.ago.to_date, next_expected_date: 5.days.from_now.to_date
    )

    preview = Assistant::Function::PreviewDeleteCategory.new(users(:family_member)).call("id" => @category.id)[:preview]

    assert_equal [ recurring_transactions(:netflix_subscription).id ], preview[:uncategorized_bills].map { |bill| bill[:id] }
    assert_equal 2, preview[:uncategorized_bill_count]
    assert_not_includes preview.to_json, "Secret rent"
  end

  test "names a bill made from a transfer fee as the user may read it, outside a request too" do
    Current.reset
    series = create_series_from_transfer_fee_to_hidden_account
    series.update!(category: @category)

    owner = @preview.call("id" => @category.id)[:preview][:uncategorized_bills]
    member = Assistant::Function::PreviewDeleteCategory.new(users(:family_member)).call("id" => @category.id)[:preview][:uncategorized_bills]

    assert_equal "Transfer fee — Transfer to Hidden Savings", owner.find { |bill| bill[:id] == series.id }[:name]
    assert_equal "Transfer fee — Transfer to another account", member.find { |bill| bill[:id] == series.id }[:name]
  end

  test "refuses a forged token, another category's token, another user's token, another tool's token and an expired one" do
    other_token = @preview.call("id" => categories(:income).id)[:preview_token]
    member_token = Assistant::Function::PreviewDeleteCategory.new(users(:family_member)).call("id" => @category.id)[:preview_token]
    transaction_token = Assistant::Function::PreviewDeleteTransaction.new(@user).call("id" => transactions(:one).id)[:preview_token]
    assert [ other_token, member_token, transaction_token ].all?(&:present?)

    [ "forged", other_token, member_token, transaction_token ].each do |token|
      assert_equal "preview_required", @fn.call("id" => @category.id, "preview_token" => token)[:error]
    end

    token = @preview.call("id" => @category.id)[:preview_token]
    travel Assistant::Function::PreviewToken::PREVIEW_TOKEN_TTL + 1.minute do
      assert_equal "preview_required", @fn.call("id" => @category.id, "preview_token" => token)[:error]
    end
    assert Category.exists?(@category.id)
  end

  test "refuses a token once the replacement was deleted after the token was checked" do
    replacement = @family.categories.create!(name: "Short-lived replacement", color: "#000000", lucide_icon: "circle")
    params = { "id" => @category.id, "replacement_id" => replacement.id }
    token = @preview.call(params)[:preview_token]

    change_after_token_check(@fn) { replacement.destroy! }
    result = @fn.call(params.merge("preview_token" => token))

    assert_equal "replacement_not_found", result[:error]
    assert_nil result[:preview_token]
    assert Category.exists?(@category.id)
    assert_equal @category, transactions(:one).reload.category
  end

  test "soft error when category not found" do
    result = @fn.call("id" => "00000000-0000-0000-0000-000000000000")

    assert_equal false, result[:success]
    assert_equal "not_found", result[:error]
  end

  test "blank replacement_id is rejected instead of uncategorizing" do
    [ "", "   " ].product([ @fn, @preview ]).each do |blank, function|
      result = function.call("id" => @category.id, "replacement_id" => blank)

      assert_equal "replacement_not_found", result[:error]
    end
    assert Category.exists?(@category.id)
    assert_equal @category, transactions(:one).reload.category
  end

  test "null replacement_id uncategorizes like an omitted one" do
    result = delete_with_preview("id" => @category.id, "replacement_id" => nil)

    assert result[:success]
    assert_not Category.exists?(@category.id)
    assert_nil transactions(:one).reload.category_id
  end

  test "soft error when replacement is the category itself" do
    [ @fn, @preview ].each do |function|
      assert_equal "invalid_replacement", function.call("id" => @category.id, "replacement_id" => @category.id)[:error]
    end
    assert Category.exists?(@category.id)
  end

  test "cannot delete or replace with a category from another family" do
    other_family = Family.create!(name: "Other", currency: "USD", locale: "en", country: "US", timezone: "UTC")
    other_cat = other_family.categories.create!(name: "Foreign", color: "#e99537", lucide_icon: "shapes")

    [ @fn, @preview ].each do |function|
      assert_equal "not_found", function.call("id" => other_cat.id)[:error]
      assert_equal "replacement_not_found", function.call("id" => @category.id, "replacement_id" => other_cat.id)[:error]
    end
    assert Category.exists?(other_cat.id)
    assert Category.exists?(@category.id)
  end

  private
    def delete_with_preview(params)
      token = @preview.call(params)[:preview_token]
      assert token.present?, "the preview issued no token"
      @fn.call(params.merge("preview_token" => token))
    end
end
