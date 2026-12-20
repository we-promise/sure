class AddPaymentMatchingToPurchases < ActiveRecord::Migration[8.1]
  def change
    # A receipt's purchase is on its transaction from the upload: matched.
    change_table :purchases, bulk: true do |t|
      t.string :status, null: false, default: "matched"
      t.jsonb :review_reasons, null: false, default: []
      t.uuid :match_candidate_entry_ids, array: true, null: false, default: []
      t.uuid :rejected_entry_ids, array: true, null: false, default: []
      t.datetime :matched_at
    end
    add_index :purchases, [ :family_id, :status ]
    add_index :purchases, [ :family_id, :ordered_on ]
  end
end
