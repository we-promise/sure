# The card's credit limit, beside `available_credit`. Providers disagree on
# what they put in `available_credit` (the limit, or the credit still
# unused), so the limit gets a column of its own. Nullable: no limit known.
class AddCreditLimitToCreditCards < ActiveRecord::Migration[8.1]
  def change
    add_column :credit_cards, :credit_limit, :decimal, precision: 10, scale: 2
  end
end
