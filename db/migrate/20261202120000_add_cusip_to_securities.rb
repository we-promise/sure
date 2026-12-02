class AddCusipToSecurities < ActiveRecord::Migration[8.1]
  def change
    add_column :securities, :cusip, :string
  end
end
