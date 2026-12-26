class AddRequiresUpdateAtToMercuryItems < ActiveRecord::Migration[8.1]
  def change
    add_column :mercury_items, :requires_update_at, :datetime
  end
end
