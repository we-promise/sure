class RequireMessageRole < ActiveRecord::Migration[8.1]
  def change
    change_column_null :messages, :role, false
    add_check_constraint :messages, "role IN ('system', 'user', 'assistant', 'tool')", name: "messages_role"
  end
end
