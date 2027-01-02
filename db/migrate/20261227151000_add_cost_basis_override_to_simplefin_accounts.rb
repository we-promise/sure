class AddCostBasisOverrideToSimplefinAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :simplefin_accounts, :cost_basis_override, :string
  end
end
