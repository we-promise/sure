class CreateWatchlistItems < ActiveRecord::Migration[8.1]
  def change
    create_table :watchlist_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid, index: false
      t.references :security, null: false, foreign_key: true, type: :uuid

      t.timestamps
    end

    add_index :watchlist_items, %i[family_id security_id], unique: true
  end
end
