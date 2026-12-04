class CreateZakatReviews < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_reviews, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.date :assessment_date, null: false
      t.string :currency, null: false
      t.string :method_version, null: false
      t.jsonb :answers, null: false
      t.jsonb :snapshot, null: false
      t.timestamps
    end
  end
end
