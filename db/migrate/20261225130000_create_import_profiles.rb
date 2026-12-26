class CreateImportProfiles < ActiveRecord::Migration[8.1]
  def change
    create_table :import_profiles, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid, index: false
      t.string :import_type, null: false
      t.string :name, null: false
      t.jsonb :settings, null: false, default: {}

      t.timestamps
    end

    add_index :import_profiles, %i[family_id import_type name], unique: true
  end
end
