require "test_helper"

class Zakat::DebtInputTest < ActiveSupport::TestCase
  test "requires an authorized liability and an attributable bound on eligible principal" do
    profile = Zakat::Profile.create!(user: users(:family_admin))
    date = Date.current
    account = accounts(:credit_card)
    account.balances.create!(date: date, currency: "USD", balance: 1_000, start_cash_balance: 1_000, flows_factor: -1)
    input = profile.debt_inputs.new(account:, as_of: date, currency: "USD", ownership_share: "0.5",
      remaining_attributable_principal: "500", eligible_principal: "501")

    assert_predicate input, :invalid?
    assert_includes input.errors.attribute_names, :eligible_principal
    input.eligible_principal = "500"
    assert_predicate input, :valid?
    input.account = accounts(:depository)
    assert_predicate input, :invalid?
    assert_includes input.errors.attribute_names, :account
  end
end
