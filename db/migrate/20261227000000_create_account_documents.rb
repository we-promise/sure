class CreateAccountDocuments < ActiveRecord::Migration[8.1]
  def change
    create_table :account_documents, id: :uuid do |t|
      t.references :family, null: false, type: :uuid, foreign_key: { on_delete: :cascade }
      # A document outlives its account; the owner is then who can still reach it.
      t.references :account, type: :uuid, foreign_key: { on_delete: :nullify }
      t.references :owner, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
      t.references :recurring_transaction, type: :uuid, foreign_key: { on_delete: :nullify }
      t.string :name, null: false
      t.string :category, null: false, default: "other"

      t.timestamps
    end
  end
end
