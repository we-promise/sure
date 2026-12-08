class AddPendingNotificationToPurchases < ActiveRecord::Migration[8.1]
  def change
    add_column :purchases, :pending_notification, :string
    add_index :purchases, :pending_notification, where: "pending_notification IS NOT NULL"
  end
end
