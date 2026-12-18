# Whether a family admin lets this person use AI. Their own choice stays in ai_enabled.
class AddAiAllowedToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :ai_allowed, :boolean, default: true, null: false
  end
end
