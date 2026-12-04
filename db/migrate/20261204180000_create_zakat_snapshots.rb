class CreateZakatSnapshots < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_snapshots, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.date :as_of, null: false
      t.string :madhab, null: false
      t.string :status, null: false
      t.string :currency, null: false
      t.decimal :zakat_due, precision: 19, scale: 4, null: false
      t.decimal :base, precision: 19, scale: 4, null: false
      t.decimal :nisab, precision: 19, scale: 4
      t.string :digest, null: false
      t.jsonb :data, null: false, default: {}
      t.timestamps

      t.index %i[user_id created_at]
    end
  end
end
