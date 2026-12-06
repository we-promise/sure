class AddAspspAuthMethodToEnableBankingItems < ActiveRecord::Migration[8.1]
  def change
    add_column :enable_banking_items, :aspsp_auth_method, :string
  end
end
