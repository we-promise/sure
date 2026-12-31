class AddProviderCreditLimitToCreditCards < ActiveRecord::Migration[8.1]
  def change
    add_column :credit_cards, :provider_credit_limit, :decimal, precision: 10, scale: 2
  end
end
