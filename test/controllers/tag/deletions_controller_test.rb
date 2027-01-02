require "test_helper"

class Tag::DeletionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @tag = tags(:one)
  end

  test "should get new" do
    get new_tag_deletion_url(@tag)
    assert_response :success
  end

  test "create with replacement" do
    replacement_tag = tags(:two)

    # The fixture transaction already carries both tags, so it must end up
    # with the replacement once; this one only carries the deleted tag.
    already_tagged = transactions(:one)
    moved = transactions(:transfer_out)
    moved.taggings.create!(tag: @tag)

    assert_difference -> { Tag.count } => -1, -> { Tagging.count } => -1 do
      post tag_deletions_url(@tag), params: { replacement_tag_id: replacement_tag.id }
    end

    assert_equal [ replacement_tag ], already_tagged.reload.tags.to_a
    assert_equal [ replacement_tag ], moved.reload.tags.to_a
  end

  test "create is refused while a goal's deposits have no exchange rate" do
    tag = families(:dylan_family).tags.create!(name: "Unconverted")
    account = Account.create!(family: families(:dylan_family), accountable: Depository.new, name: "No rate", currency: "USD", balance: 500)
    account.entries.create!(name: "Pay", date: Date.current, amount: -100, currency: "GBP", entryable: Transaction.new(tags: [ tag ]))
    families(:dylan_family).goals.create!(name: "Trip", currency: "USD") { |goal| goal.goal_accounts.build(account: account, fill_tag: tag) }
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    assert_no_difference -> { Tag.count } do
      post tag_deletions_url(tag)
    end
    assert_match "GBP", flash[:alert]
  end

  test "create is refused when the replacement fills another goal from the same account" do
    family = families(:dylan_family)
    account = Account.create!(family: family, accountable: Depository.new, name: "Shared", currency: "USD", balance: 500)
    old_tag, replacement = %w[Old New].map { |name| family.tags.create!(name: name) }
    { "Trip" => old_tag, "Car" => replacement }.each do |name, tag|
      family.goals.create!(name: name, currency: "USD") { |goal| goal.goal_accounts.build(account: account, fill_tag: tag) }
    end

    assert_no_difference -> { Tag.count } do
      post tag_deletions_url(old_tag), params: { replacement_tag_id: replacement.id }
    end
    assert_match "Car", flash[:alert]
  end

  test "create without replacement" do
    affected_transactions = @tag.transactions

    assert affected_transactions.count > 0

    assert_difference -> { Tag.count } => -1, -> { Tagging.count } => affected_transactions.count * -1 do
      post tag_deletions_url(@tag)
    end
  end

  test "create with invalid or cross-family tag_id returns not found" do
    other_family_tag = families(:empty).tags.create!(name: "Other family tag")

    assert_no_difference -> { Tag.count } do
      post tag_deletions_url(tag_id: other_family_tag.id)
    end

    assert_response :not_found
  end

  test "create with invalid replacement_tag_id returns not found" do
    assert_no_difference -> { Tag.count } do
      post tag_deletions_url(@tag), params: { replacement_tag_id: "missing" }
    end

    assert_response :not_found
  end
end
