class AddProviderAmountToHoldings < ActiveRecord::Migration[8.1]
  def change
    add_column :holdings, :provider_amount, :decimal, precision: 19, scale: 4
  end
end
