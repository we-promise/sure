class AllowHifoAndLifoCostBasisMethods < ActiveRecord::Migration[8.1]
  def change
    remove_check_constraint :accounts, "cost_basis_method IN ('average', 'fifo')", name: "accounts_cost_basis_method_known"
    add_check_constraint :accounts, "cost_basis_method IN ('average', 'fifo', 'hifo', 'lifo')", name: "accounts_cost_basis_method_known"
  end
end
