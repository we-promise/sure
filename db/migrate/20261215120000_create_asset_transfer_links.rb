class CreateAssetTransferLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :asset_transfer_links, id: :uuid do |t|
      t.references :outgoing_entry, type: :uuid, null: false, index: { unique: true }, foreign_key: { to_table: :entries, on_delete: :cascade }
      t.references :incoming_entry, type: :uuid, null: false, index: { unique: true }, foreign_key: { to_table: :entries, on_delete: :cascade }
      t.jsonb :confirmation_snapshot, null: false
      t.timestamps
    end
  end
end
