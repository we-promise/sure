class CreateZakatInquiries < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_muftis, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.timestamps
    end

    create_table :zakat_inquiries, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.text :question, null: false
      t.text :answer
      t.references :answered_by, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
      t.datetime :answered_at
      t.timestamps

      t.index %i[answered_at created_at]
    end
  end
end
