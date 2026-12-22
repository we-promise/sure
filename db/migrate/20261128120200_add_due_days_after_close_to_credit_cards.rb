# A due date set a number of days after the statement closes, for banks
# whose close moves from month to month. Nullable: the fixed due day applies.
class AddDueDaysAfterCloseToCreditCards < ActiveRecord::Migration[8.1]
  def change
    add_column :credit_cards, :due_days_after_close, :integer
    add_check_constraint :credit_cards, "due_days_after_close BETWEEN 1 AND 60",
      name: "chk_credit_cards_due_days_after_close"
  end
end
