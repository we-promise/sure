# What the account can still spend, as Redbark's balances endpoint reports
# it beside the current balance. For a credit card, owed + available is the
# credit limit. Nullable: not every reading carries it.
class AddAvailableBalanceToRedbarkAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :redbark_accounts, :available_balance, :decimal, precision: 19, scale: 4
  end
end
