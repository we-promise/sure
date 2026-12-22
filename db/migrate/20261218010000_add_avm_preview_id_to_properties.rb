class AddAvmPreviewIdToProperties < ActiveRecord::Migration[8.1]
  def change
    add_column :properties, :avm_preview_id, :uuid
    add_index :properties, :avm_preview_id, unique: true
  end
end
