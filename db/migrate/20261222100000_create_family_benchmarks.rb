class CreateFamilyBenchmarks < ActiveRecord::Migration[8.1]
  def change
    create_table :family_benchmarks, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid, index: false
      t.references :security, null: false, foreign_key: true, type: :uuid
      t.boolean :primary, null: false, default: false

      t.timestamps
    end

    add_index :family_benchmarks, %i[family_id security_id], unique: true
    add_index :family_benchmarks, :family_id, unique: true, where: '"primary"',
      name: "index_family_benchmarks_on_family_id_where_primary"
  end
end
