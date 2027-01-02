# The model and endpoint that answered, and the usual route when another stood in, as on messages.
class AddServingRouteToRecurringTransactionSuggestions < ActiveRecord::Migration[8.1]
  def change
    add_column :recurring_transaction_suggestions, :ai_model, :string
    add_column :recurring_transaction_suggestions, :ai_endpoint, :string
    add_column :recurring_transaction_suggestions, :ai_switched_from, :string
  end
end
