# A series made from a transfer leg's or fee's name ("Transfer fee — Transfer
# to Savings") keeps the account that name refers to, so the name is shown
# without it to someone who cannot open that account (Transfer::NamedAccount).
class AddNamedAccountToRecurringTransactions < ActiveRecord::Migration[8.1]
  def change
    add_column :recurring_transactions, :named_account, :jsonb, default: {}, null: false
  end
end
