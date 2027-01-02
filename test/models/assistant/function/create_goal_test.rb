require "test_helper"

class Assistant::Function::CreateGoalTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @depository = accounts(:depository)
    @fn = Assistant::Function::CreateGoal.new(@user)
  end

  test "to_definition returns valid JSON shape" do
    definition = @fn.to_definition
    assert_equal "create_goal", definition[:name]
    assert_kind_of String, definition[:description]
    assert_equal "object", definition[:params_schema][:type]
    assert_includes definition[:params_schema][:required], "name"
    assert_not_includes definition[:params_schema][:required], "target_amount"
    assert_includes definition[:params_schema][:required], "linked_account_names"
  end

  test "creates a goal with linked accounts" do
    # A fresh account, not one the goal fixtures already claim in full:
    # GoalAccount refuses a second whole-balance link on a contested account,
    # and this function has no way to pass an earmark.
    unclaimed = Account.create!(
      family: @family, accountable: Depository.new,
      name: "Vacation Savings", currency: "USD", balance: 2_000
    )

    assert_difference -> { Goal.count } => 1,
                      -> { GoalAccount.count } => 1 do
      result = @fn.call(
        "name" => "Vacation",
        "target_amount" => 1500,
        "target_date" => 3.months.from_now.to_date.iso8601,
        "linked_account_names" => [ unclaimed.name ]
      )

      assert result[:success]
      assert_match(/Vacation/, result[:message])
      assert result[:url].present?
      assert_equal "USD", result[:currency]
    end
  end

  test "soft error when name is missing" do
    result = @fn.call("target_amount" => 100, "linked_account_names" => [ @depository.name ])
    assert_equal false, result[:success]
    assert_equal "name_required", result[:error]
  end

  test "creates a goal without a target" do
    account = Account.create!(family: @family, accountable: Depository.new, name: "Spare", currency: "USD", balance: 100)

    result = @fn.call("name" => "Rainy day", "linked_account_names" => [ account.name ])

    assert result[:success], result.inspect
    assert_nil result[:target_amount_formatted]
    assert_not Goal.find(result[:goal_id]).targeted?
  end

  test "soft error when target_amount is zero" do
    result = @fn.call("name" => "X", "target_amount" => 0, "linked_account_names" => [ @depository.name ])
    assert_equal false, result[:success]
    assert_equal "target_amount_invalid", result[:error]
  end

  test "soft error when no linked accounts" do
    result = @fn.call("name" => "X", "target_amount" => 100, "linked_account_names" => [])
    assert_equal false, result[:success]
    assert_equal "no_linked_accounts", result[:error]
    assert_kind_of Array, result[:available_accounts]
    assert(result[:available_accounts].all? { |a| a.is_a?(Hash) && a.key?(:name) })
  end

  test "soft error when account name doesn't match" do
    result = @fn.call("name" => "X", "target_amount" => 100, "linked_account_names" => [ "Nonexistent Account" ])
    assert_equal false, result[:success]
    assert_equal "unknown_accounts", result[:error]
    assert_includes result[:unknown_names], "Nonexistent Account"
  end

  test "mixed-currency accounts fund one goal in the family currency" do
    usd = Account.create!(family: @family, accountable: Depository.new, name: "USD Pot", currency: "USD", balance: 100)
    eur = Account.create!(family: @family, accountable: Depository.new, name: "EUR Pot", currency: "EUR", balance: 100)
    result = @fn.call(
      "name" => "Mixed",
      "target_amount" => 100,
      "linked_account_names" => [ usd.name, eur.name ]
    )
    assert result[:success]
    assert_equal @family.primary_currency_code, result[:currency]
    assert_equal [ usd.id, eur.id ].sort, Goal.find(result[:goal_id]).linked_accounts.pluck(:id).sort
  end

  test "scopes to the user's family" do
    other_family = Family.create!(name: "Other", currency: "USD", locale: "en", country: "US", timezone: "UTC")
    Account.create!(family: other_family, accountable: Depository.new, name: "Foreign Checking", currency: "USD", balance: 100)

    result = @fn.call(
      "name" => "X",
      "target_amount" => 100,
      "linked_account_names" => [ "Foreign Checking" ]
    )
    assert_equal false, result[:success]
    assert_equal "unknown_accounts", result[:error]
  end

  # --- Review follow-up (#3166) ---

  # The function always built whole-account links, so once exclusivity landed a
  # second goal on the same account failed with a generic validation error —
  # while the account list still advertised it as available. A common request
  # ("save for a holiday too") became an unexplained refusal.
  test "an account another goal claims in full is refused with a reason, not a validation failure" do
    account = Account.create!(family: @family, accountable: Depository.new,
                              name: "Claimed Pot", currency: "USD", balance: 5_000)
    @family.goals.create!(name: "Precaution", target_amount: 5_000, currency: "USD") do |g|
      g.goal_accounts.build(account: account)
    end

    result = @fn.call("name" => "Holiday", "target_amount" => 1_000,
                      "linked_account_names" => [ account.name ])

    assert_equal false, result[:success]
    assert_equal "account_claimed_in_full", result[:error]
    assert_includes result[:claimed_account_names], account.name
  end

  test "the same account is accepted once an earmark says how much to take" do
    account = Account.create!(family: @family, accountable: Depository.new,
                              name: "Claimed Pot", currency: "USD", balance: 5_000)
    @family.goals.create!(name: "Precaution", target_amount: 5_000, currency: "USD") do |g|
      g.goal_accounts.build(account: account)
    end

    result = @fn.call("name" => "Holiday", "target_amount" => 1_000,
                      "linked_account_names" => [ account.name ],
                      "earmarks" => { account.name => 1_000 })

    assert_equal true, result[:success]
    assert_equal 1_000, Goal.find(result[:goal_id]).goal_accounts.first.allocated_amount.to_d
  end

  # The list is what the assistant reasons from; without this it had no way to
  # know an account could not be taken whole.
  test "the account list says what is left and what is already claimed" do
    account = Account.create!(family: @family, accountable: Depository.new,
                              name: "Claimed Pot", currency: "USD", balance: 5_000)
    @family.goals.create!(name: "Precaution", target_amount: 5_000, currency: "USD") do |g|
      g.goal_accounts.build(account: account)
    end

    result = @fn.call("name" => "X", "target_amount" => 100, "linked_account_names" => [])
    listed = result[:available_accounts].find { |a| a[:name] == account.name }

    assert listed[:claimed_in_full]
    assert listed.key?(:free_to_earmark)
  end

  # A member works from the accounts they own or were shared, as on the web's
  # goal form; another member's private account is neither listed nor linkable.
  test "a member is not shown another member's private account" do
    member = users(:family_member)
    hidden = accounts(:connected)
    assert_not member.accessible_accounts.exists?(hidden.id)

    result = Assistant::Function::CreateGoal.new(member).call("name" => "X", "target_amount" => 100, "linked_account_names" => [])
    listed = result[:available_accounts].map { |a| a[:name] }

    assert_includes listed, accounts(:depository).name
    assert_not_includes listed, hidden.name
  end

  test "a member cannot link another member's private account" do
    member = users(:family_member)
    hidden = accounts(:connected)

    assert_no_difference -> { Goal.count } do
      result = Assistant::Function::CreateGoal.new(member).call(
        "name" => "X", "target_amount" => 100,
        "linked_account_names" => [ hidden.name ],
        "earmarks" => { hidden.name => 50 }
      )

      assert_equal "unknown_accounts", result[:error]
      assert_equal [ hidden.name ], result[:unknown_names]
      assert_not_includes result[:available_accounts].map { |a| a[:name] }, hidden.name
    end
  end

  # A private account with the same name must not turn the member's own
  # account ambiguous, which would tell them it exists.
  test "a private account sharing a name with the member's own is not counted" do
    member = users(:family_member)
    own = Account.create!(family: @family, owner: member, accountable: Depository.new,
                          name: accounts(:connected).name, currency: "USD", balance: 300)

    result = Assistant::Function::CreateGoal.new(member).call(
      "name" => "Mine", "target_amount" => 100, "linked_account_names" => [ own.name ]
    )

    assert result[:success], result.inspect
    assert_equal [ own.id ], Goal.find(result[:goal_id]).linked_accounts.pluck(:id)
  end

  # As on the web's goal form: a link earmarks part of the balance and writes
  # nothing to the account, so a read-only share is enough.
  test "a member can link an account shared with them read-only" do
    member = users(:family_member)
    shared = Account.create!(family: @family, owner: @user, accountable: Depository.new,
                             name: "Shared Pot", currency: "USD", balance: 1_000)
    shared.account_shares.create!(user: member, permission: "read_only")

    result = Assistant::Function::CreateGoal.new(member).call(
      "name" => "Shared", "target_amount" => 100, "linked_account_names" => [ shared.name ]
    )

    assert result[:success], result.inspect
    assert_equal [ shared.id ], Goal.find(result[:goal_id]).linked_accounts.pluck(:id)
  end
end
