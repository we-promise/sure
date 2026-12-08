class AddCreditLimitProvenanceToCreditCards < ActiveRecord::Migration[8.1]
  def change
    add_column :credit_cards, :credit_limit, :decimal, precision: 10, scale: 2
    add_column :credit_cards, :available_credit_meaning, :string
  end
end
