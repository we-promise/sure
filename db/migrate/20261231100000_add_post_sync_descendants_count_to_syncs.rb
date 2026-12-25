class AddPostSyncDescendantsCountToSyncs < ActiveRecord::Migration[8.1]
  def change
    add_column :syncs, :post_sync_descendants_count, :integer
  end
end
