require "test_helper"

class DashboardFilterTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @food = @family.categories.create!(name: "Filter Food")
    @groceries = @family.categories.create!(name: "Filter Groceries", parent: @food)
    @dining = @family.categories.create!(name: "Filter Dining", parent: @food)
    @taxes = @family.categories.create!(name: "Filter Taxes")
    @filter = DashboardFilter.new(@user, "outflows_donut_categories")
  end

  test "saves what was offered and left unchecked, for that filter only" do
    @filter.update!(offered_ids: [ @taxes.id, @food.id, @groceries.id, @dining.id ], checked_ids: [ @food.id, @groceries.id, @dining.id ])

    assert_equal [ @taxes.id ], reloaded.hidden_ids
    assert_empty DashboardFilter.new(@user.reload, "spending_trend_categories").hidden_ids
    assert_empty DashboardFilter.new(users(:family_member), "outflows_donut_categories").hidden_ids
  end

  test "leaves the user's other preferences alone" do
    @user.update!(preferences: { "section_order" => [ "money_flow" ] })
    @filter.update!(offered_ids: [ @taxes.id ], checked_ids: [])

    assert_equal [ "money_flow" ], @user.reload.preferences["section_order"]
  end

  test "a form that didn't offer a hidden category leaves it hidden" do
    @filter.update!(offered_ids: [ @taxes.id ], checked_ids: [])
    @filter.update!(offered_ids: [ @food.id ], checked_ids: [ @food.id ])

    assert_equal [ @taxes.id ], reloaded.hidden_ids
  end

  test "a partly checked group saves its unchecked subcategories, not the parent" do
    group = [ @food.id, @groceries.id, @dining.id ]
    @filter.update!(offered_ids: group, checked_ids: [ @groceries.id ])
    assert_equal [ @dining.id ], reloaded.hidden_ids

    @filter.update!(offered_ids: group, checked_ids: [])
    assert_includes reloaded.hidden_ids, @food.id
  end

  test "saves the uncategorized choice" do
    @filter.update!(offered_ids: [ Category::UNCATEGORIZED_FILTER_VALUE ], checked_ids: [])
    assert_equal [ Category::UNCATEGORIZED_FILTER_VALUE ], reloaded.hidden_ids
  end

  test "never saves an unknown or another family's id, and drops a deleted one" do
    other = Family.create!(name: "Other", currency: "USD").categories.create!(name: "Not mine")
    @filter.update!(offered_ids: [ other.id, "not-a-uuid", SecureRandom.uuid, @taxes.id ], checked_ids: [ "junk" ])
    assert_equal [ @taxes.id ], reloaded.hidden_ids

    @taxes.destroy!
    DashboardFilter.new(@user.reload, "outflows_donut_categories").update!(offered_ids: [ @food.id ], checked_ids: [ @food.id ])
    assert_empty reloaded.hidden_ids
  end

  test "saves only accounts the user can see" do
    member = users(:family_member)
    shared, unshared = accounts(:depository), accounts(:investment)
    DashboardFilter.new(member, "money_flow_accounts").update!(offered_ids: [ shared.id, unshared.id ], checked_ids: [])

    assert_equal [ shared.id ], DashboardFilter.new(member.reload, "money_flow_accounts").hidden_ids
  end

  test "an account hidden before it was unshared is still hidden once shared again" do
    member = users(:family_member)
    checking, card = accounts(:depository), accounts(:credit_card)
    filter = -> { DashboardFilter.new(User.find(member.id), "money_flow_accounts") }
    filter.call.update!(offered_ids: [ card.id ], checked_ids: [])

    card.account_shares.where(user: member).destroy_all
    filter.call.update!(offered_ids: [ checking.id ], checked_ids: [])
    assert_equal [ card.id, checking.id ].sort, filter.call.hidden_ids.sort
  end

  test "shown ids are nil when none of them is hidden, and empty when all are" do
    filter = DashboardFilter.new(@user, "money_flow_accounts")
    first, second = @family.accounts.ids.first(2)
    assert_nil filter.shown_ids([ first, second ])

    filter.update!(offered_ids: [ first ], checked_ids: [])
    assert_equal [ second ], filter.shown_ids([ first, second ])
    assert_nil filter.shown_ids([ second ])
    assert_equal [], filter.shown_ids([ first ])

    filter.clear!
    assert_nil filter.shown_ids([ first, second ])
  end

  test "rejects a filter that doesn't exist" do
    assert_raises(ArgumentError) { DashboardFilter.new(@user, "section_order") }
  end

  private
    def reloaded
      DashboardFilter.new(User.find(@user.id), @filter.key)
    end
end
