class AddJointAccountToTradeRepublicItems < ActiveRecord::Migration[8.1]
  def change
    add_column :trade_republic_items, :subject_id, :string
    add_reference :trade_republic_items, :session_source, type: :uuid, foreign_key: { to_table: :trade_republic_items }
  end
end
