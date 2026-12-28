class AddExpectedAnnualReturnToGoals < ActiveRecord::Migration[8.1]
  def change
    # A fraction, as on retirement_plans. NULL is no return assumed, so every
    # existing goal keeps its figures.
    add_column :goals, :expected_annual_return, :decimal, precision: 6, scale: 4

    add_check_constraint :goals,
      "expected_annual_return >= -0.5 AND expected_annual_return <= 0.5",
      name: "chk_goals_expected_annual_return"
  end
end
