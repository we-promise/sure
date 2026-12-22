class AddNewInvestmentTransfersAsSpendingToFamilies < ActiveRecord::Migration[8.1]
  def change
    add_column :families, :new_investment_transfers_as_spending, :boolean, default: true, null: false
  end
end
