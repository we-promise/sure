class AddUniqueActiveItemIndexToPluggyItems < ActiveRecord::Migration[8.1]
  # One active connection per Pluggy item in a family: two would share the
  # item, and deleting either deletes it at Pluggy for both.
  def change
    add_index :pluggy_items, [ :family_id, :pluggy_item_id ],
              unique: true,
              where: "scheduled_for_deletion = false AND pluggy_item_id IS NOT NULL AND pluggy_item_id <> ''",
              name: "index_pluggy_items_on_family_and_active_item",
              if_not_exists: true
  end
end
