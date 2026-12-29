class AddFetchStampsToSecurities < ActiveRecord::Migration[8.1]
  def change
    add_column :securities, :brand_logo_fetched_at, :datetime
    add_column :securities, :brand_logo_fetched_from, :string
    add_column :securities, :details_fetched_at, :datetime
    add_column :securities, :details_fetched_from, :string
  end
end
