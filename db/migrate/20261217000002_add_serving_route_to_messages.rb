# The endpoint that wrote each reply, beside ai_model, and the usual route when another stood in.
class AddServingRouteToMessages < ActiveRecord::Migration[8.1]
  def change
    add_column :messages, :ai_endpoint, :string
    add_column :messages, :ai_switched_from, :string
  end
end
