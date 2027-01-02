class AddRefundSuggestionsEnabledToFamilies < ActiveRecord::Migration[8.1]
  def change
    add_column :families, :refund_suggestions_enabled, :boolean, default: false, null: false
  end
end
