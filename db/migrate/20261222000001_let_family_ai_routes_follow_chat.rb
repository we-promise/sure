class LetFamilyAiRoutesFollowChat < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_family_routes, :follows_chat, :boolean, default: false, null: false
    add_column :ai_family_route_entries, :reasoning_effort, :string
  end
end
