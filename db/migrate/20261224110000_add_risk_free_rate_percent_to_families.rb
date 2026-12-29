class AddRiskFreeRatePercentToFamilies < ActiveRecord::Migration[8.1]
  def change
    add_column :families, :risk_free_rate_percent, :decimal, precision: 5, scale: 2
  end
end
