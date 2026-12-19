# A card's minimum payment as a share of each statement balance with a
# floor, for cards whose minimum is a rule rather than a fixed amount.
# Both nullable: without a percentage the fixed minimum_payment applies.
class AddMinimumPaymentRuleToCreditCards < ActiveRecord::Migration[8.1]
  def change
    add_column :credit_cards, :minimum_payment_percent, :decimal, precision: 5, scale: 2
    add_column :credit_cards, :minimum_payment_floor, :decimal, precision: 10, scale: 2
    add_check_constraint :credit_cards, "minimum_payment_percent BETWEEN 0 AND 100",
      name: "chk_credit_cards_minimum_payment_percent"
  end
end
