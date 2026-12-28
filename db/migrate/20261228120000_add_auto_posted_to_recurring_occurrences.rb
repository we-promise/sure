class AddAutoPostedToRecurringOccurrences < ActiveRecord::Migration[8.1]
  def change
    add_column :recurring_occurrences, :auto_posted, :boolean, default: false, null: false
  end
end
