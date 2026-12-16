class AddPurchaseNotifications < ActiveRecord::Migration[8.1]
  def change
    change_table :purchases, bulk: true do |t|
      t.date :match_deadline_on
      t.datetime :unmatched_notified_at
      t.string :pending_notification
    end
    add_index :purchases, :pending_notification, where: "pending_notification IS NOT NULL"
  end
end
