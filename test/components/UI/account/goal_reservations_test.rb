require "test_helper"

class UI::Account::GoalReservationsTest < ViewComponent::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    Current.session = @user.sessions.create!
    @family = @user.family
    @account = Account.create!(family: @family, accountable: Depository.new, name: "Everyday", currency: "USD", balance: 1_000)
    @tag = @family.tags.create!(name: "Holiday fund")
  end

  test "shows each goal's share and what is left free" do
    create_transaction(account: @account, amount: -300, tags: [ @tag ])
    create_goal("Holiday", fill_tag: @tag)
    create_goal("Rainy day", allocated_amount: 200)
    create_goal("Old", allocated_amount: 400).archive!

    render_inline(component)

    assert_text "Holiday"
    assert_text I18n.t("accounts.goal_reservations.by_tag", tag: "Holiday fund")
    assert_text "$300.00"
    assert_text "Rainy day"
    assert_no_text "Old"
    assert_equal [ 500, 500 ], [ component.reserved_money.amount, component.free_money.amount ]
  end

  test "says so when goals claim more than the account holds" do
    create_goal("Big", allocated_amount: 900)
    create_goal("Bigger", allocated_amount: 1_100)

    render_inline(component)

    assert_text I18n.t("accounts.goal_reservations.over_reserved")
    assert_equal 0, component.free_money.amount
  end

  test "renders nothing without a goal or without preview features" do
    assert_not component.render?

    create_goal("Rainy day", allocated_amount: 200)
    assert component.render?

    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    Current.session = @user.reload.sessions.create!
    assert_not component.render?
  end

  private
    def component = UI::Account::GoalReservations.new(account: @account)

    def create_goal(name, **link)
      @family.goals.create!(name: name, currency: "USD") { |goal| goal.goal_accounts.build(account: @account, **link) }
    end
end
