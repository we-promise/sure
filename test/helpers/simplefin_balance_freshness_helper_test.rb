require "test_helper"

class SimplefinBalanceFreshnessHelperTest < ActionView::TestCase
  include SimplefinItemsHelper

  setup do
    @visible = OpenStruct.new(id: "visible", name: "Visible Checking")
    @hidden = OpenStruct.new(id: "hidden", name: "Private Savings")
    @fresh = SimplefinAccount.new(balance_date: 2.hours.ago)
    @stale = SimplefinAccount.new(balance_date: 120.hours.ago)
    @unknown = SimplefinAccount.new(balance_date: nil)
    @fresh.stubs(:current_account).returns(@visible)
    @stale.stubs(:current_account).returns(@hidden)
    @unknown.stubs(:current_account).returns(@visible)
  end

  test "only includes visible linked accounts" do
    unlinked = SimplefinAccount.new
    unlinked.stubs(:current_account).returns(nil)
    association = mock
    association.expects(:includes)
      .with(:account, :linked_account)
      .returns([ @fresh, @stale, unlinked ])
    item = mock
    item.stubs(:simplefin_accounts).returns(association)
    assert_equal [ @fresh ],
      simplefin_visible_balance_accounts(item, [ @visible ])
  end

  test "uses batched accounts without querying the item" do
    item = mock
    item.stubs(:id).returns("item")
    item.expects(:simplefin_accounts).never
    @simplefin_balance_accounts_map = { "item" => [ @fresh, @stale ] }

    assert_equal [ @fresh ], simplefin_visible_balance_accounts(item, [ @visible ])
  end

  test "renders recent provider balance" do
    render partial: "simplefin_items/balance_freshness",
      locals: { provider_accounts: [ @fresh ] }
    assert_includes rendered, "Visible Checking"
    assert_includes rendered, "about 2 hours ago"
    assert_not_includes rendered, "Stale -"
  end

  test "renders stale provider balance warning" do
    render partial: "simplefin_items/balance_freshness",
      locals: { provider_accounts: [ @stale ] }
    assert_includes rendered, "Stale -"
    assert_select ".text-warning", count: 2
  end

  test "renders unknown provider timestamp" do
    render partial: "simplefin_items/balance_freshness",
      locals: { provider_accounts: [ @unknown ] }
    assert_includes rendered, "Balance timestamp unavailable"
  end

  test "renders collapsed summary with freshness counts" do
    render partial: "simplefin_items/balance_freshness",
      locals: { provider_accounts: [ @fresh, @stale, @unknown ] }
    assert_select "details.simplefin-balance-freshness", count: 1
    assert_select "details.simplefin-balance-freshness[open]", count: 0
    assert_includes rendered, "1 recent"
    assert_includes rendered, "1 stale"
    assert_includes rendered, "1 unknown"
  end

  test "does not render section for empty accounts" do
    render partial: "simplefin_items/balance_freshness",
      locals: { provider_accounts: [] }
    assert_empty rendered.strip
  end
end
