class AddCostBasisUnknownToHoldings < ActiveRecord::Migration[8.1]
  def change
    add_column :holdings, :cost_basis_unknown, :boolean, default: false, null: false
  end
end
