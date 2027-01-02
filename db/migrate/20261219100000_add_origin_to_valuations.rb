class AddOriginToValuations < ActiveRecord::Migration[8.1]
  def change
    add_column :valuations, :origin, :string
  end
end
